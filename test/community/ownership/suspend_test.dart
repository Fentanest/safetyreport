import '../sharing_fixture.dart';
// D88 §5 "A 정지·공유 신고 삭제": server sessions are gone (401) and the
// contributor is suspended (403 contributor_suspended). The app shows the
// existing re-login / suspended notice and NEVER treats a 401 as an Auth-user
// deletion: no local reset, no data removal, no consent-history reset.
import 'dart:convert';
import 'dart:io';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/soft_reset.dart' show CommunityReset;
import 'package:safetyreport/community/upload/community_uploader.dart';
import 'package:safetyreport/community/upload/upload_background.dart';
import 'package:safetyreport/services/app_prefs_keys.dart';
import 'package:safetyreport/services/community_auth_config.dart';

const connectionId = '11111111-2222-4333-8444-555555555555';

class _Tokens implements CommunityTokenSource {
  @override
  Future<CommunityTokenResult> getAccessTokenResult({String? rejected}) async =>
      const CommunityTokenResult(CommunityTokenStatus.ok, 'acc');
}

void main() {
  sqfliteFfiInit();
  final config = CommunityAuthConfig.validate(
    url: 'https://proj.supabase.test',
    key: 'sb_publishable_test',
  );
  late CommunityStore store;
  late Directory dir;

  setUp(() async {
    SharedPreferences.setMockInitialValues({
      AppPrefsKeys.baseUrl: 'https://pc.invalid',
      AppPrefsKeys.apiKey: 'synthetic',
    });
    FlutterSecureStorage.setMockInitialValues({
      'community_connection_v1': jsonEncode({
        'connection_id': connectionId,
        'dataset_key': 'ds1',
        'writer_epoch': 1,
      }),
    });
    dir = await Directory.systemTemp.createTemp('sr_susp_');
    store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfi,
    );
    await store.setContext({
      'contributor_fingerprint': 'fp1',
      'connection_id': connectionId,
      'writer_epoch': 1,
      'dataset_key': 'ds1',
      'consent_grant_id': 'grant-1',
      'policy_version': '2026-09-28.1',
      'consent_text_sha256': 'abc',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    await store.setMeta('sentinel_local_data', 'kept');
  });
  tearDown(() async {
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  CommunityAccountClient client(int code, Map<String, Object?> body) =>
      CommunityAccountClient(
        supabaseUrl: config.supabaseUrl,
        publishableKey: config.publishableKey,
        client: MockClient(
          (_) async => http.Response.bytes(utf8.encode(jsonEncode(body)), code),
        ),
      );
  Future<String?> cachedState() async {
    final raw = (await SharedPreferences.getInstance()).getString(
      'community_gate_cache_v1',
    );
    return raw == null ? null : (jsonDecode(raw) as Map)['state'] as String?;
  }

  Future<void> expectLocalDataKept() async {
    expect(await store.meta('sentinel_local_data'), 'kept');
    expect(await CommunityReset.pending(store), isNull);
  }

  test(
    '401 after the server deleted the sessions = re-login, not a reset',
    () async {
      final r = await refreshGateHeadless(store, sharing: AllowedSharing(),
        config: config,
        tokens: _Tokens(),
        client: client(401, {
          'error': {'code': 'auth_required', 'message': 'm'},
        }),
      );
      expect(r, HeadlessGate.blocked);
      expect(await cachedState(), 'kakao_reauth_required');
      await expectLocalDataKept();
    },
  );

  test(
    '403 contributor_suspended = suspended notice, local data untouched',
    () async {
      final r = await refreshGateHeadless(store, sharing: AllowedSharing(),
        config: config,
        tokens: _Tokens(),
        client: client(403, {
          'error': {'code': 'contributor_suspended', 'message': 'm'},
        }),
      );
      expect(r, HeadlessGate.blocked);
      expect(await cachedState(), 'suspended');
      await expectLocalDataKept();
    },
  );

  test('suspended status body in a 200 is also the suspended notice', () async {
    final r = await refreshGateHeadless(store, sharing: AllowedSharing(),
      config: config,
      tokens: _Tokens(),
      client: client(200, {
        'protocol': 1,
        'gate': {'kakao': true},
        'policy': {
          'required_version': '2026-09-28.1',
          'consent_text_sha256': 'abc',
        },
        'consent': {
          'state': 'active',
          'grant_id': 'grant-1',
          'policy_version': '2026-09-28.1',
          'consent_text_sha256': 'abc',
        },
        'contributor': {'status': 'suspended'},
        'connection': {
          'connection_id': connectionId,
          'status': 'active',
          'bound_to_current_session': true,
        },
        'account': {'fingerprint': 'fp1', 'display_name': 't'},
      }),
    );
    expect(r, HeadlessGate.blocked);
    expect(await cachedState(), 'suspended');
    await expectLocalDataKept();
  });
}
