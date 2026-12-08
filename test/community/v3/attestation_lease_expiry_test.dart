// Regression for the upload lease silently expiring while the native
// Play Integrity token is being minted.
//
// The real product path is exercised end to end:
//   V3AppRuntime.upload -> issueV3UploadSession -> prove('upload')
//   -> AttestationHandshake.run -> AndroidAttestationProvider.channel(token)
//
// Without the repair the handshake's current() at handshake.dart only renews
// the upload lease when less than uploadLeaseRenewBefore (60s) is left. A lease
// with 65s left is therefore not renewed at the gate right before token; when
// the token call consumes 75s the lease is already dead at the next gate and
// the upload stops with context_mismatch. With the repair both the upload and
// v3-attestation leases are renewed to a full uploadLeaseDuration (120s) in the
// same transaction before token, so the 75s elapsed leaves the lease alive.
//
// The v3-attestation lease is also asserted to be uploadLeaseDuration (120s),
// not the old five-minute value.
import 'dart:convert';
import 'dart:io';

import 'package:community_attestation/community_attestation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/attestation/handshake.dart'
    show AttestationExchangeFailure;
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart' show isoUtc;
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/community/upload/upload_lease.dart';
import 'package:safetyreport/community/v3/app_runtime.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/wire.dart' show v3Hash;
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:sqflite/sqflite.dart' show Transaction;

import '../auth/auth_fence_fixture.dart';
import '../fake_account.dart';
import '../ownership/common_status_test.dart' as ownership;
import 'normal_source_fixture.dart';
import 'upload_test.dart' as wire;
import '../attestation_handshake_test.dart' as provider_fixture;

class _Auth extends StubAuthService {
  _Auth() {
    setPhase(CommunityAccountPhase.connected);
  }

  @override
  Future<String?> sessionUserId() async => NormalSourceFixture.owner;

  @override
  Future<({String owner, String loginEpoch})?> workLogIdentity() async =>
      (owner: NormalSourceFixture.owner, loginEpoch: 'work-log-scope');

  @override
  Future<ExternalAuthSession?> externalAuthSession() async =>
      const ExternalAuthSession(
        ownerId: NormalSourceFixture.owner,
        loginInstance: 'original-login-instance',
        usable: true,
      );

  @override
  Future<String?> uploadAttestationSessionIdentity() async =>
      'synthetic-upload-session';
}

class _Units implements AuthBusinessUnitProvider {
  _Units(this.port);
  final WritePort port;
  @override
  Future<T> withUnit<T>(
    String uuid,
    Future<T> Function(AuthExecutionContext) body,
  ) async {
    expect(uuid, 'db-1');
    return AuthExecutionContext.run(port, body);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late NormalSourceFixture f;
  late _Auth auth;
  late _Units units;
  late http.Client client;
  late V3Http api;
  late provider_fixture.Provider provider;
  Future<String> Function() onToken = () async => 'synthetic-integrity';
  var sequence = 0;
  String? lock;

  const nonceKeyId = '22222222-2222-4222-8222-222222222222';
  const sessionId = '11111111-1111-4111-8111-111111111111';
  const leaseOwner = 'synthetic-lease';

  Map<String, Object?> nonceResponse() => {
    'protocol': 3,
    'challenge_id': '99999999-9999-4999-8999-999999999999',
    'key_id': nonceKeyId,
    'request_hash': 'A' * 43,
    'key_fingerprint': v3Hash(provider.jwk),
  };

  Map<String, Object?> sessionResponse() {
    final at = DateTime.now().toUtc();
    final scope = wire.issued(overrides: f.context).scope.fields;
    return {
      'protocol': 3,
      'purpose': 'upload',
      'account_id': NormalSourceFixture.owner,
      'policy_version': null,
      'upload_scope': scope,
      'session_id': sessionId,
      'key_id': nonceKeyId,
      'issued_at': at.toIso8601String(),
      'renew_after': at.add(const Duration(minutes: 50)).toIso8601String(),
      'expires_at': at.add(const Duration(hours: 1)).toIso8601String(),
    };
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({'sharing_selected_v1': true});
    FlutterSecureStorage.setMockInitialValues({});
    f = NormalSourceFixture();
    await f.open();
    await f.store.setMeta('db_incarnation', 'db-1');
    await f.store.db.execute(AuthCommitFence.schema);
    await f.store.db.insert('auth_authority', {
      'id': 1,
      'format_version': 1,
      'db_incarnation': 'db-1',
      'auth_generation': 1,
      'phase': 'stable',
      'owner_id': NormalSourceFixture.owner,
      'login_instance': 'original-login-instance',
    });
    auth = _Auth();
    units = _Units(WritePort());
    AuthCommitFenceBindings.businessUnits = units;
    provider = provider_fixture.Provider();
    onToken = () async => 'synthetic-integrity';
    sequence = 0;
    lock = null;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, (call) async {
          final id = (call.arguments as Map)['lease_id'] as String;
          if (call.method == 'authLockSessionAcquire') {
            if (lock != null && lock != id) return false;
            lock = id;
            return true;
          }
          if (call.method == 'authLockSessionRelease') {
            expect(lock, id);
            lock = null;
            return null;
          }
          throw MissingPluginException();
        });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AndroidAttestationProvider.channel, (
          call,
        ) async {
          switch (call.method) {
            case 'key':
              return {'public_key_jwk': provider.jwk};
            case 'deviceInfo':
              return <String, Object?>{};
            case 'nextSequence':
              return ++sequence;
            case 'sign':
              return Uint8List.fromList([0x30, 6, 2, 1, 1, 2, 1, 1]);
            case 'token':
              return onToken();
            default:
              throw MissingPluginException(call.method);
          }
        });
    client = MockClient((request) async {
      final route = request.url.path.split('/functions/v1/').last;
      final body = request.headers['content-encoding'] == 'gzip'
          ? (jsonDecode(utf8.decode(gzip.decode(request.bodyBytes))) as Map)
                .cast<String, Object?>()
          : (jsonDecode(utf8.decode(request.bodyBytes)) as Map)
                .cast<String, Object?>();
      final Map<String, Object?> response;
      if (route == 'community-ingest-v3/attestation/nonce') {
        // Simulate the wall-clock already consumed before the gate right
        // before the native token call: only 65s remain, which is at or above
        // uploadLeaseRenewBefore, so the old current() would not renew.
        await f.store.db.update(
          'leases',
          {
            'until': isoUtc(
              DateTime.now().toUtc().add(const Duration(seconds: 65)),
            ),
          },
          where: 'name=?',
          whereArgs: ['upload'],
        );
        response = nonceResponse();
      } else if (route == 'community-ingest-v3/attestation/session') {
        response = sessionResponse();
      } else if (route == 'community-account/status') {
        response = {
          'account': {'consent_epoch': 3},
          'upload_allowed': {
            'can_issue_upload_session': {'allowed': true, 'code': 'allowed'},
            'can_upload_batch': {'allowed': true, 'code': 'allowed'},
          },
        };
      } else if (route == 'community-ingest-v3/ownership-status') {
        response = ownership.page(account: ownership.allowedCtl('8'));
      } else {
        response = await f.server.post(
          route,
          body,
          compressed: route == 'community-ingest-v3',
        );
      }
      return http.Response(jsonEncode(response), 200);
    });
    api = V3Http(
      origin: 'https://example.supabase.co',
      publicKey: 'synthetic',
      client: client,
      token: ({rejected}) async => 'synthetic',
      current: () async => true,
      statusReads: StatusReadCache.shared,
    );
  });

  tearDown(() async {
    final oldCloud = CloudAvailability.shared;
    CloudAvailability.shared = null;
    oldCloud?.dispose();
    AuthCommitFenceBindings.businessUnits = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AndroidAttestationProvider.channel, null);
    client.close();
    await f.close();
  });

  V3AppRuntime runtime() => V3AppRuntime.forTesting(
    auth: auth,
    identity: (owner: NormalSourceFixture.owner, loginEpoch: 'work-log-scope'),
    client: client,
    api: api,
    store: f.store,
    sharing: f.sharing,
  );

  Future<Map<String, int>> upload(V3AppRuntime value) => value.upload(
    f.context,
    '2.7.5',
    'realtime',
    ownsLease: () async =>
        throw StateError('raw external lease writer forbidden'),
    leaseOwner: leaseOwner,
  );

  test(
    'a slow native token does not expire the upload lease mid-attestation',
    () async {
      await f.seed(1);
      await f.observe(1, 'upload lease expiry body');

      var tokens = 0;
      double? uploadLeft;
      double? attestationLeft;

      Future<String> onTokenImpl() async {
        tokens++;
        final now = DateTime.now().toUtc();
        final upload = (await f.store.leaseRow('upload'))!;
        final attestation = (await f.store.leaseRow('v3-attestation'))!;
        uploadLeft =
            DateTime.parse(
              upload['until'] as String,
            ).difference(now).inMilliseconds /
            1000;
        attestationLeft =
            DateTime.parse(
              attestation['until'] as String,
            ).difference(now).inMilliseconds /
            1000;
        // The token request consumed 75s of wall clock. This is applied after
        // the gate at handshake.dart ran, so only a gate that renewed the
        // upload lease keeps it alive.
        await f.store.db.update(
          'leases',
          {
            'until': isoUtc(
              DateTime.parse(
                upload['until'] as String,
              ).subtract(const Duration(seconds: 75)),
            ),
          },
          where: 'name=?',
          whereArgs: ['upload'],
        );
        return 'synthetic-integrity';
      }

      onToken = onTokenImpl;
      final result = await upload(runtime());

      expect(tokens, 1);
      expect(
        uploadLeft,
        closeTo(uploadLeaseDuration.inSeconds, 3),
        reason: 'the upload lease must be renewed to a full lease before token',
      );
      expect(
        attestationLeft,
        closeTo(uploadLeaseDuration.inSeconds, 3),
        reason: 'v3-attestation must use uploadLeaseDuration, not five minutes',
      );
      expect(result['acked'], 1, reason: 'counts=$result');
      expect(f.server.sent, hasLength(1));
      expect(await f.store.leaseRow('v3-attestation'), isNull);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('prove never revives an expired or stolen upload lease', () async {
    final runtimeValue = runtime();
    Future<bool> renew(Transaction tx) =>
        f.store.renewLease('upload', leaseOwner, uploadLeaseDuration, tx);

    // Expired: renewLease must refuse, so prove must stop at context_mismatch.
    await f.store.db.update(
      'leases',
      {
        'until': isoUtc(
          DateTime.now().toUtc().subtract(const Duration(seconds: 1)),
        ),
      },
      where: 'name=?',
      whereArgs: ['upload'],
    );
    await expectLater(
      runtimeValue.prove(
        'upload',
        context: f.context,
        sessionBinding: f.context,
        renewUploadLease: renew,
      ),
      throwsA(
        isA<AttestationExchangeFailure>().having(
          (e) => e.code,
          'code',
          'context_mismatch',
        ),
      ),
    );
    final expired = (await f.store.leaseRow('upload'))!;
    expect(
      DateTime.parse(
        expired['until'] as String,
      ).isBefore(DateTime.now().toUtc()),
      isTrue,
      reason: 'an expired lease must stay expired',
    );

    // A different live owner: the old owner must not renew or continue.
    await f.store.db.update(
      'leases',
      {
        'owner': 'another-run',
        'until': isoUtc(DateTime.now().toUtc().add(const Duration(minutes: 5))),
      },
      where: 'name=?',
      whereArgs: ['upload'],
    );
    await expectLater(
      runtimeValue.prove(
        'upload',
        context: f.context,
        sessionBinding: f.context,
        renewUploadLease: renew,
      ),
      throwsA(
        isA<AttestationExchangeFailure>().having(
          (e) => e.code,
          'code',
          'context_mismatch',
        ),
      ),
    );
    expect((await f.store.leaseRow('upload'))?['owner'], 'another-run');
  });
}
