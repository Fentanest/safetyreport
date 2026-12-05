import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:community_attestation/community_attestation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/attestation/handshake.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/attestation/upload_session_cache.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/client.dart';
import 'package:safetyreport/community/v3/wire.dart';

import '../fixed_random.dart';

// b46: an expired device-check nonce (409 `attestation_nonce_expired`) must not
// stop every community request, must keep its original failure type, and must
// not turn into a one-second retry storm. A real Google/ingest 503 still keeps
// the shared cooldown AND its original error visible (no `cloud_cooldown` veil).

const _url = 'https://proj.supabase.test';
const _account = '11111111-1111-4111-8111-111111111111';
const _connection = '22222222-2222-4222-8222-222222222222';
const _grant = '33333333-3333-4333-8333-333333333333';
const _keyId = '44444444-4444-4444-8444-444444444444';
const _sessionId = '55555555-5555-4555-8555-555555555555';
const _dataset = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

class Provider implements AttestationProvider {
  int tokens = 0;
  final jwk = {
    'kty': 'EC',
    'crv': 'P-256',
    'x': 'A' * 43,
    'y': 'B' * 43,
  };
  @override
  Future<Map<String, Object?>> key() async => {'public_key_jwk': jwk};
  @override
  Future<Uint8List> sign(Uint8List bytes) async => bytes;
  @override
  Future<String> token({
    required int cloudProjectNumber,
    required String requestHash,
  }) async => 'synthetic-${++tokens}';
}

class Rows implements AttestationPendingStore {
  final values = <String, Map<String, Object?>>{};
  @override
  Future<Map<String, Object?>?> load(String scope) async => values[scope];
  @override
  Future<void> save(String scope, Map<String, Object?> value) async {
    values[scope] = jsonDecode(jsonEncode(value)) as Map<String, Object?>;
  }

  @override
  Future<void> clear(String scope) async {
    values.remove(scope);
  }
}

Map<String, Object?> nonceBody(Provider provider, int n) => {
  'protocol': 3,
  'challenge_id': '66666666-6666-4666-8666-${n.toString().padLeft(12, '0')}',
  'request_hash': 'A' * 43,
  'key_fingerprint': v3Hash(provider.jwk),
  'key_id': _keyId,
};

Map<String, Object?> uploadSession(DateTime at) => {
  'protocol': 3,
  'purpose': 'upload',
  'account_id': _account,
  'policy_version': null,
  'upload_scope': {
    'account_id': _account,
    'dataset_key': _dataset,
    'connection_id': _connection,
    'consent_grant_id': _grant,
    'consent_epoch': 1,
    'writer_epoch': 1,
    'policy_version': 'test',
  },
  'session_id': _sessionId,
  'key_id': _keyId,
  'issued_at': at.toIso8601String(),
  'renew_after': at.add(const Duration(minutes: 50)).toIso8601String(),
  'expires_at': at.add(const Duration(hours: 1)).toIso8601String(),
};

Map<String, Object?> errorBody(
  String code, {
  String reason = 'attestation_temporary',
  String mode = 'reattest',
  int? retryAfterSeconds,
}) => {
  'error': {
    'code': code,
    'reason_code': reason,
    'retry_mode': mode,
    'retryable': true,
    'retry_after_seconds': ?retryAfterSeconds,
  },
};

void main() {
  sqfliteFfiInit();

  late Directory tmp;
  late String dbPath;
  late CommunityStore store;
  late CloudAvailability cloud;
  late DateTime clock;
  late Provider provider;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('b46_nonce_test_');
    dbPath = '${tmp.path}/community.db';
    store = await CommunityStore.open(
      scopeRoot: '$dbPath.scope',
      path: dbPath,
      factory: databaseFactoryFfi,
    );
    clock = DateTime.utc(2026, 12, 6, 12);
    cloud = CloudAvailability(
      store,
      _url,
      now: () => clock,
      random: const FixedRandom(),
    );
    CloudAvailability.shared = cloud;
    provider = Provider();
  });

  tearDown(() async {
    CloudAvailability.shared = null;
    cloud.dispose();
    await CommunityStore.closeForTest(dbPath);
    await tmp.delete(recursive: true);
  });

  Map<String, Object?> nonceScope() => {
    'purpose': 'upload',
    'account_id': _account,
    'policy_version': 'test',
    'policy_sha256': 'a' * 64,
    'connection_id': _connection,
    'dataset_key': _dataset,
  };

  Future<Map<String, Object?>> handshake(
    V3Http api, {
    required Rows pending,
    required List<Duration> delays,
    int maxAttempts = 2,
  }) => CloudAvailability.withWriteExecutor(
    store.transaction,
    () => V3Http.withNormalCloud(
      () => AttestationHandshake(
        provider: provider,
        transport: api,
        pending: pending,
        current: () async => true,
        delay: (duration) async => delays.add(duration),
      ).run(
        nonceScope: nonceScope(),
        authGeneration: 'login',
        cloudProjectNumber: 1,
        device: {},
        maxAttempts: maxAttempts,
      ),
    ),
  );

  V3Http api(
    http.Client client, {
    required List<String?> tokenRejections,
  }) => V3Http(
    origin: _url,
    publicKey: 'public',
    client: client,
    current: () async => true,
    token: ({rejected}) async {
      tokenRejections.add(rejected);
      return 'token';
    },
  );

  test('M1: 409 nonce expiry silently re-attests and never touches the shared cooldown', () async {
    var nonces = 0, sessions = 0;
    final tokenRejections = <String?>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/attestation/nonce')) {
        return http.Response(
          jsonEncode(nonceBody(provider, ++nonces)),
          200,
        );
      }
      if (path.endsWith('/attestation/session')) {
        sessions++;
        if (sessions == 1) {
          return http.Response(
            jsonEncode(
              errorBody('attestation_nonce_expired', retryAfterSeconds: 1),
            ),
            409,
          );
        }
        return http.Response(jsonEncode(uploadSession(clock)), 200);
      }
      // Positive control: a real service failure in the same harness.
      return http.Response(
        jsonEncode(errorBody('service_unavailable')),
        503,
        headers: {'retry-after': '30'},
      );
    });
    addTearDown(client.close);
    final delays = <Duration>[];
    final pending = Rows();
    final result = await handshake(
      api(client, tokenRejections: tokenRejections),
      pending: pending,
      delays: delays,
    );

    expect(result['session_id'], _sessionId);
    expect(nonces, 2);
    expect(provider.tokens, 2, reason: 'fresh Play Integrity token per re-attest');
    expect(
      tokenRejections,
      isNotEmpty,
      reason: 'each nonce/session request authenticates',
    );
    expect(
      tokenRejections.every((rejected) => rejected == null),
      isTrue,
      reason: 'Bearer never refreshed',
    );
    expect(pending.values, isEmpty);
    expect(await cloud.coolingDown(), isFalse);
    expect(await cloud.consecutiveFailures(), 0);
    expect(delays, [const Duration(seconds: 1)]);

    // Positive control (Neon 3): the same harness DOES cool down on a real 503.
    final direct = api(client, tokenRejections: tokenRejections);
    await expectLater(
      CloudAvailability.withWriteExecutor(
        store.transaction,
        () => V3Http.withNormalCloud(
          () => direct.post('community-ingest-v3', {}),
        ),
      ),
      throwsA(isA<V3ServerFailure>()),
    );
    expect(await cloud.coolingDown(), isTrue);
  });

  test('M3: 503 same_request re-reads inside the minute without a shared cooldown', () async {
    var nonces = 0;
    final sent = <Map<String, Object?>>[];
    final tokenRejections = <String?>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/attestation/nonce')) {
        return http.Response(jsonEncode(nonceBody(provider, ++nonces)), 200);
      }
      final body = (jsonDecode(request.body) as Map).cast<String, Object?>();
      sent.add(body);
      if (sent.length == 1) {
        return http.Response(
          jsonEncode(
            errorBody(
              'attestation_unavailable',
              mode: 'same_request',
              retryAfterSeconds: 30,
            ),
          ),
          503,
          headers: {'retry-after': '30'},
        );
      }
      return http.Response(jsonEncode(uploadSession(clock)), 200);
    });
    addTearDown(client.close);
    final delays = <Duration>[];
    final result = await handshake(
      api(client, tokenRejections: tokenRejections),
      pending: Rows(),
      delays: delays,
    );

    expect(result['session_id'], _sessionId);
    expect(sent.length, 2);
    expect(sent[0], sent[1], reason: 'same_request keeps the exact body');
    expect(delays, [const Duration(seconds: 30)]);
    expect(await cloud.coolingDown(), isFalse);
    expect(await cloud.consecutiveFailures(), 0);
  });

  test('M4a: real Google 503 keeps the cooldown and the original error, no ghost retry', () async {
    var nonces = 0, sessions = 0;
    final tokenRejections = <String?>[];
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/attestation/nonce')) {
        return http.Response(jsonEncode(nonceBody(provider, ++nonces)), 200);
      }
      sessions++;
      return http.Response(
        jsonEncode(errorBody('attestation_unavailable')),
        503,
        headers: {'retry-after': '30'},
      );
    });
    addTearDown(client.close);
    final delays = <Duration>[];
    final pending = Rows();
    await expectLater(
      handshake(
        api(client, tokenRejections: tokenRejections),
        pending: pending,
        delays: delays,
      ),
      throwsA(
        isA<V3ServerFailure>()
            .having((e) => e.code, 'code', 'attestation_unavailable')
            .having((e) => e.reason, 'reason', 'attestation_temporary')
            .having(
              (e) => e.retryAfter,
              'retryAfter follows the real cooldown',
              const Duration(seconds: 300),
            ),
      ),
    );
    expect(nonces, 1);
    expect(sessions, 1, reason: 'no ghost second attempt inside the cooldown');
    expect(delays, isEmpty);
    expect(await cloud.coolingDown(), isTrue);
    expect(await cloud.consecutiveFailures(), 1);
    expect(
      await cloud.deadline(),
      clock.add(const Duration(seconds: 300)),
    );
    expect(pending.values, isEmpty);
  });

  test('M4b: ordinary ingest 503 exposes the full shared cooldown as retryAfter', () async {
    final tokenRejections = <String?>[];
    final client = MockClient(
      (_) async => http.Response(
        jsonEncode(errorBody('service_unavailable')),
        503,
        headers: {'retry-after': '30'},
      ),
    );
    addTearDown(client.close);
    final direct = api(client, tokenRejections: tokenRejections);
    await expectLater(
      CloudAvailability.withWriteExecutor(
        store.transaction,
        () => V3Http.withNormalCloud(
          () => direct.post('community-ingest-v3', {}),
        ),
      ),
      throwsA(
        isA<V3ServerFailure>().having(
          (e) => e.retryAfter,
          'retryAfter follows the real cooldown',
          const Duration(seconds: 300),
        ),
      ),
    );
    expect(await cloud.coolingDown(), isTrue);
  });

  test('M5: configuration-error 503 keeps the cooldown and the original code', () async {
    var nonces = 0;
    final tokenRejections = <String?>[];
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/attestation/nonce')) {
        return http.Response(jsonEncode(nonceBody(provider, ++nonces)), 200);
      }
      return http.Response(
        jsonEncode(
          errorBody(
            'attestation_configuration_error',
            reason: 'attestation_configuration_error',
          ),
        ),
        503,
        headers: {'retry-after': '30'},
      );
    });
    addTearDown(client.close);
    await expectLater(
      handshake(
        api(client, tokenRejections: tokenRejections),
        pending: Rows(),
        delays: <Duration>[],
      ),
      throwsA(
        isA<V3ServerFailure>()
            .having(
              (e) => e.code,
              'code',
              'attestation_configuration_error',
            )
            .having(
              (e) => e.reason,
              'reason',
              'attestation_configuration_error',
            ),
      ),
    );
    expect(await cloud.coolingDown(), isTrue);
    expect(await cloud.consecutiveFailures(), 1);
  });

  test('M6: a single-token takeover provider gets the server failure, not needs_auth', () async {
    final tokenRejections = <String?>[];
    final client = MockClient(
      (_) async => http.Response(
        jsonEncode(
          errorBody('attestation_nonce_expired', retryAfterSeconds: 1),
        ),
        409,
      ),
    );
    addTearDown(client.close);
    final direct = api(client, tokenRejections: tokenRejections);
    await expectLater(
      CloudAvailability.withWriteExecutor(
        store.transaction,
        () => V3Http.withNormalCloud(
          () => direct.post('community-ingest-v3/attestation/session', {
            'protocol': 3,
            'request_id': '77777777-7777-4777-8777-777777777777',
          }),
        ),
      ),
      throwsA(
        isA<V3ServerFailure>()
            .having((e) => e.code, 'code', 'attestation_nonce_expired')
            .having((e) => e.httpStatus, 'status', 409)
            .having((e) => e.retryable, 'retryable', isTrue)
            .having((e) => e.mode, 'mode', AttestationRetryMode.reattest)
            .having((e) => e.reason, 'reason', 'attestation_temporary')
            .having(
              (e) => e.retryAfter,
              'retryAfter',
              const Duration(seconds: 1),
            ),
      ),
    );
    expect(tokenRejections, [null]);
    expect(await cloud.coolingDown(), isFalse);
  });

  test('M9: repeated 409 backs off per session and keeps the failure type', () async {
    const account = 'nonce-wait-account';
    final sessions = Rows(), waits = Rows(), rejects = Rows();
    var sessionsSent = 0;
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/attestation/nonce')) {
        return http.Response(jsonEncode(nonceBody(provider, sessionsSent)), 200);
      }
      sessionsSent++;
      if (clock.isBefore(DateTime.utc(2026, 12, 6, 13, 1, 30))) {
        return http.Response(
          jsonEncode(
            errorBody('attestation_nonce_expired', retryAfterSeconds: 1),
          ),
          409,
        );
      }
      return http.Response(jsonEncode(uploadSession(clock)), 200);
    });
    addTearDown(client.close);
    final tokenRejections = <String?>[];
    final transport = api(client, tokenRejections: tokenRejections);

    UploadSessionCache cache() => UploadSessionCache(
      sessions: sessions,
      cooldown: waits,
      rejections: rejects,
      now: () => clock,
      nonceExpiryWaitFailure: (duration) => V3Failure(
        'attestation_nonce_expired',
        retryable: true,
        httpStatus: 409,
        reason: 'attestation_temporary',
        mode: AttestationRetryMode.reattest,
        retryAfter: duration,
      ),
    );

    Future<Map<String, Object?>> get() => cache().get(
      scope: 'scope',
      account: account,
      binding: {
        'account_id': _account,
        'dataset_key': _dataset,
        'connection_id': _connection,
        'consent_grant_id': _grant,
        'consent_epoch': 1,
        'policy_version': 'test',
        'writer_epoch': 1,
      },
      current: () async => true,
      issue: () => CloudAvailability.withWriteExecutor(
        store.transaction,
        () => V3Http.withNormalCloud(
          () => AttestationHandshake(
            provider: provider,
            transport: transport,
            pending: Rows(),
            current: () async => true,
            delay: (_) async {},
          ).run(
            nonceScope: nonceScope(),
            authGeneration: 'login',
            cloudProjectNumber: 1,
            device: {},
            maxAttempts: 2,
          ),
        ),
      ),
    );

    await expectLater(
      get(),
      throwsA(
        isA<V3ServerFailure>()
            .having((e) => e.code, 'code', 'attestation_nonce_expired')
            .having((e) => e.reason, 'reason', 'attestation_temporary')
            .having((e) => e.httpStatus, 'status', 409)
            .having(
              (e) => e.retryAfter,
              'first wait',
              const Duration(seconds: 90),
            ),
      ),
    );
    expect(await cloud.coolingDown(), isFalse);
    expect(await cloud.consecutiveFailures(), 0);
    expect(waits.values[account], {
      'until_ms': clock.add(const Duration(seconds: 90)).millisecondsSinceEpoch,
      'stage': 1,
      'code': 'attestation_nonce_expired',
    });
    final afterFirst = sessionsSent;

    clock = clock.add(const Duration(seconds: 89));
    await expectLater(
      get(),
      throwsA(
        isA<V3Failure>()
            .having((e) => e.code, 'code', 'attestation_nonce_expired')
            .having(
              (e) => e.retryAfter,
              'still the same wait',
              const Duration(seconds: 1),
            ),
      ),
    );
    expect(sessionsSent, afterFirst, reason: 'no HTTP while waiting');

    clock = clock.add(const Duration(seconds: 1)); // start + 90s
    await expectLater(
      get(),
      throwsA(
        isA<V3ServerFailure>().having(
          (e) => e.retryAfter,
          'escalated to one hour',
          const Duration(hours: 1),
        ),
      ),
    );
    expect(waits.values[account]!['stage'], 2);
    expect(waits.values[account]!['code'], 'attestation_nonce_expired');

    clock = clock.add(const Duration(seconds: 3600)); // start + 3690s
    final issued = await get();
    expect(issued['session_id'], _sessionId);
    expect(waits.values[account], {'until_ms': 0, 'stage': 0});

    // A fresh instance (another isolate) rebuilds the public failure from the
    // persisted nonce-expiry wait instead of relabelling it `rate_limited`.
    final otherWaits = Rows();
    await otherWaits.save('isolated', {
      'until_ms': clock.add(const Duration(minutes: 1)).millisecondsSinceEpoch,
      'stage': 1,
      'code': 'attestation_nonce_expired',
    });
    await expectLater(
      UploadSessionCache(
        sessions: Rows(),
        cooldown: otherWaits,
        rejections: Rows(),
        now: () => clock,
        nonceExpiryWaitFailure: (duration) => V3Failure(
          'attestation_nonce_expired',
          retryable: true,
          httpStatus: 409,
          reason: 'attestation_temporary',
          mode: AttestationRetryMode.reattest,
          retryAfter: duration,
        ),
      ).get(
        scope: 'scope',
        account: 'isolated',
        binding: const {},
        current: () async => true,
        issue: () async => throw StateError('isolate issued unexpectedly'),
      ),
      throwsA(
        isA<V3Failure>().having(
          (e) => e.code,
          'code',
          'attestation_nonce_expired',
        ),
      ),
    );
  });
}
