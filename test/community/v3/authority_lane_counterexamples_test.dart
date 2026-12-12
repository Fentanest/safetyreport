import '../sharing_fixture.dart';
// Counterexamples for the authority lane; no production-source edits required.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/run_identity.dart';
import 'package:safetyreport/community/v3/wire.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/sync_operation_admission.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'upload_test.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late CommunityStore store;
  late CommunityAuthService auth;
  late V3AppRuntime runtime;
  late UploadRunSnapshot snapshot;
  late http.Client client;
  late fixture.Api server;
  int nativeCalls = 0;
  const owner = '33333333-3333-4333-8333-333333333333';
  final dataset = 'a' * 64;
  final jwk = {'kty': 'EC', 'crv': 'P-256', 'x': 'A' * 43, 'y': 'B' * 43};
  final binding = <String, Object?>{
    'connection_id': '55555555-5555-4555-8555-555555555555',
    'consent_grant_id': '66666666-6666-4666-8666-666666666666',
    'writer_epoch': 7,
  };
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    dir = await Directory.systemTemp.createTemp('m3b-lane-review-');
    await databaseFactory.setDatabasesPath(dir.path);
    SharedPreferences.setMockInitialValues({'appMode': 'standalone'});
    FlutterSecureStorage.setMockInitialValues({
      CommunityAuthService.sessionKey: jsonEncode({
        'user_id': owner,
        'login_instance': 'fixed-login',
        'access_token': 'synthetic.${base64Url.encode(utf8.encode(jsonEncode({'session_id': '77777777-7777-4777-8777-777777777777', 'iss': 'https://proj.supabase.test/auth/v1'}))).replaceAll('=', '')}.signature',
        'refresh_token': 'synthetic-refresh',
        'expires_at': 4102444800,
        'connected_at': '2026-10-01T00:00:00Z',
        'state': 'active',
      }),
    });
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    server = fixture.Api();
    nativeCalls = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, (call) async {
          nativeCalls++;
          return switch (call.method) {
            'key' => {'public_key_jwk': jwk},
            'deviceInfo' => <String, Object?>{},
            'token' => 'synthetic-integrity',
            'sign' => Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]),
            'nextSequence' => 1,
            _ => throw StateError('unexpected native call ${call.method}'),
          };
        });
    client = MockClient((r) async {
      final route = r.url.path.split('/functions/v1/').last;
      final compressed = r.headers['content-encoding'] == 'gzip';
      final body =
          (jsonDecode(
                    utf8.decode(
                      compressed ? gzip.decode(r.bodyBytes) : r.bodyBytes,
                    ),
                  )
                  as Map)
              .cast<String, Object?>();
      Map<String, Object?> response;
      if (route == 'community-account/status') {
        response = {
          'account': {'consent_epoch': 3},
          'upload_allowed': {
            'can_issue_upload_session': {'allowed': true, 'code': 'allowed'},
            'can_upload_batch': {'allowed': true, 'code': 'allowed'},
          },
        };
      } else if (route.endsWith('/attestation/nonce')) {
        response = {
          'protocol': 3,
          'challenge_id': '99999999-9999-4999-8999-999999999999',
          'key_id': fixture.issued().keyId,
          'request_hash': 'A' * 43,
          'key_fingerprint': v3Hash(jwk),
        };
      } else if (route.endsWith('/attestation/session')) {
        final now = DateTime.now().toUtc();
        response = {
          'protocol': 3,
          'purpose': 'upload',
          'session_id': fixture.issued().sessionId,
          'key_id': fixture.issued().keyId,
          'account_id': owner,
          'policy_version': null,
          'issued_at': now.toIso8601String(),
          'renew_after': now.add(const Duration(minutes: 30)).toIso8601String(),
          'expires_at': now.add(const Duration(hours: 1)).toIso8601String(),
          'upload_scope': {
            'account_id': owner,
            'dataset_key': dataset,
            ...binding,
            'consent_epoch': 3,
            'policy_version': 'test',
          },
        };
      } else {
        response = await server.post(route, body, compressed: compressed);
      }
      return http.Response(jsonEncode(response), 200);
    });
    auth = CommunityAuthService(
      storage: const FlutterSecureStorage(),
      config: CommunityAuthConfig.validate(
        url: 'https://proj.supabase.test',
        key: 'sb_publishable_test',
      ),
    );
    store = await CommunityStore.open(scopeRoot: '${dir.path}/scope');
    await store.setMeta('local_dataset_id', 'local');
    await store.setMeta('db_incarnation', 'test-db');
    await store.db.execute(AuthCommitFence.schema);
    await store.db.insert('auth_authority',{'id':1,'format_version':1,'db_incarnation':'test-db','auth_generation':1,
      'phase':'stable','owner_id':owner,'login_instance':'fixed-login'});
    await store.setContext({
      'contributor_fingerprint': sha256
          .convert(utf8.encode('sr-community-account|v1|$owner'))
          .toString()
          .substring(0, 32),
      'dataset_key': dataset,
      ...binding,
      'policy_version': 'test',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    await store.acquireLease(
      'upload',
      'upload-owner',
      const Duration(minutes: 5),
    );
    final personal = await LocalDbService.db;
    await personal.insert('reports', {
      'ID': 'normal-source',
      'category': 'traffic',
      '신고번호': 'TEST',
    });
    final body = utf8.encode(
      '{"result":{"C_NO":"normal-source","text":"normal report"}}',
    );
    await personal.insert('report_detail_raw', {
      'ID': 'normal-source',
      'raw_zlib': Uint8List.fromList(zlib.encode(body)),
      'raw_sha256': sha256.convert(body).toString(),
      'raw_size': body.length,
      'fetched_at': '2026-10-01T00:00:00Z',
      'source': 'crawl',
    });
    snapshot = await resolveUploadRunSnapshot(
      store: store,
      context: (await store.activeContext())!,
      owner: owner,
    );
    runtime = V3AppRuntime.forTesting(
      auth: auth,
      identity: (await auth.workLogIdentity())!,
      client: client,
      api: V3Http(
        origin: 'https://proj.supabase.test',
        publicKey: 'sb_publishable_test',
        client: client,
        token: ({rejected}) async => 'synthetic',
        current: () async => true,
      ),
      store: store,
      sharing:AllowedSharing(),
    );
    // Setup's new store writes OWNER's creation receipt (one native
    // inspectExistingInstallation); denied() counts only the upload under test.
    nativeCalls = 0;
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    client.close();
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    await LocalDbService.closeDb();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });
  Future<void> denied(String code) async {
    final rawBefore=await (await LocalDbService.db).query('report_detail_raw');
    await expectLater(runtime.uploadWithProductAuthority(
      (await store.activeContext())!,'test','realtime',ownsLease:() async=>true,
      leaseOwner:'upload-owner',fixedRunId:snapshot.runId,fixedRunScope:snapshot),
      throwsA(isA<V3Failure>().having((e)=>e.code,'code',code)));
    expect(server.sent,isEmpty);
    expect(nativeCalls,0);
    expect(await (await LocalDbService.db).query('report_detail_raw'),rawBefore);
    final tables=await store.db.rawQuery("SELECT 1 FROM sqlite_master WHERE type='table' AND name='legacy_outbox_disposition'");
    if(tables.isNotEmpty) expect(await store.db.query('legacy_outbox_disposition'),isEmpty);
  }

  test(
    'D183: missing native common writer cannot fall back to unitless normal JSON',
    () => denied('native_execution_unavailable'),
  );
  test(
    'D209: another owner cannot be borrowed without its opaque participant',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final sync = SyncOperationAdmission.run(
        () async {
          entered.complete();
          await release.future;
        },
        null,
        openStore: () async => store,
      );
      await entered.future;
      try {
        await denied('normal_admission_busy');
      } finally {
        release.complete();
        await sync;
      }
    },
  );
}
