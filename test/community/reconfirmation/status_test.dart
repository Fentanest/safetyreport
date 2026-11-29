import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/legacy_owner_scope.dart';
import 'package:safetyreport/services/community_auth_config.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';

import '../../support/kakao_owner.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/status_read_cache.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import 'package:safetyreport/community/reconfirmation/official_account_reconfirmation.dart';
import 'package:safetyreport/community/v3/normal_observation.dart';
import 'package:safetyreport/community/update_requirement.dart';

const _binding = (
  owner: '550e8400-e29b-41d4-a716-446655440000',
  dataset: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  connection: '2ae9cc75-a4eb-41f1-a7ec-cc5ed80d88c8',
  grant: 'e6e2fbb3-04ae-49b3-8ab0-1be4b4738152',
  epoch: 316,
  sourceApp: 'safetyreport-mobile',
  sourceMode: 'standalone',
  policy: '2026-10-21.1',
  policyHash:
      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
);

Map<String, Object?> _response() => {
  'protocol': 1,
  'gate': <String, Object?>{'kakao': true, 'consent': true, 'can_enter': true},
  'account': {
    'fingerprint': normalContributor(_binding.owner),
    'display_name': 'fixture',
    'hidden_reason': [],
    'recovery_required': false,
    'recovery_epoch': null,
    'consent_epoch': 1,
    'eligibility_revision': '0',
  },
  'contributor': {'status': 'active'},
  'policy': {
    'required_version': _binding.policy,
    'consent_text_sha256': _binding.policyHash,
  },
  'consent': {
    'state': 'active',
    'grant_id': _binding.grant,
    'policy_version': _binding.policy,
    'consent_text_sha256': _binding.policyHash,
  },
  'official_account': {'dataset_key': _binding.dataset},
  'connection': <String, Object?>{
    'status': 'active',
    'bound_to_current_session': true,
    'writer_epoch': _binding.epoch,
    'dataset_key': _binding.dataset,
    'source_app': _binding.sourceApp,
    'source_mode': _binding.sourceMode,
  },
  'server_time': DateTime.now().toUtc().toIso8601String(),
  'ingest': <String, Object?>{
    'contracts': [2, 3],
    'paused': false,
  },
  'account_upload': {
    'state': 'allowed',
    'reason': null,
    'inquiry_id': null,
    'revision': '0',
    'blocked_at': null,
  },
  'upload_allowed': {
    'can_issue_upload_session': {'allowed': true, 'code': 'allowed'},
    'can_upload_batch': {'allowed': false, 'code': 'upload_session_required'},
  },
};

Map<String, Object?> _productionStatus() {
  final raw = _response();
  (raw['gate'] as Map)['reasons'] = [];
  (raw['account'] as Map)['eligibility_revision'] = '20511';
  (raw['consent'] as Map)['granted_at'] = '2026-10-21T12:05:23.33524+00:00';
  (raw['official_account'] as Map)['bound_at'] = '2026-10-21T12:05:23Z';
  (raw['connection'] as Map)
    ..remove('dataset_key')
    ..['last_accepted_revision'] = 2468;
  raw['ingest'] = {
    ...raw['ingest'] as Map,
    'raw_policy_version': _binding.policy,
    'pause_message': null,
    'resume_at': null,
  };
  raw['upload_allowed'] = {
    ...raw['upload_allowed'] as Map,
    'can_rebind': {'code': 'allowed', 'allowed': true},
    'can_register_connection': {'code': 'allowed', 'allowed': true},
  };
  raw['ownership_block_version'] = 1;
  raw['client_notice'] = {
    'level': 'required',
    'message': 'Fixture notice',
    'min_version': {'pc': '3.6.0', 'mobile': '2.7.0'},
    'url': {'pc': 'https://fixture.example/pc', 'mobile': playStoreUrl},
    'deadline': null,
  };
  raw['client_requirement'] = {
    'min_version': {'pc': null, 'mobile': '2.7.0'},
    'url': {'pc': null, 'mobile': playStoreUrl},
    'message': 'Fixture requirement',
    'enforce_from': '2026-11-26T15:35:03.331Z',
  };
  raw['server_time'] = '2026-11-27T00:52:17.450Z';
  return raw;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final requests = <http.Request>[];
  Future<ReconfirmationStatus> read(
    Future<http.Response> Function() reply, {
    Future<bool> Function()? current,
    void Function(Future<http.Response>)? onActual,
    Duration timeout = const Duration(seconds: 1),
  }) =>
      ReconfirmationStatusReader(
        origin: 'https://fixture.example',
        publicKey: 'fixture-key',
        client: MockClient((request) async {
          requests.add(request);
          return reply();
        }),
        timeout: timeout,
        onActualRequest: onActual,
      ).read(
        bearer: 'fixture-bearer',
        binding: _binding,
        current: current ?? () async => true,
      );

  setUp(() {
    requests.clear();
    CommunityAccountClient.versionForTest = '2.7.8';
  });
  tearDown(() => CommunityAccountClient.versionForTest = null);

  test('206 production status confirms the existing writer on 2.7.8', () async {
    final raw = _productionStatus();
    final omitted = await read(() async => http.Response(jsonEncode(raw), 200));
    expect(omitted.accountStatus.raw['client_notice'], raw['client_notice']);
    expect(omitted.accountStatus.officialDatasetKey, _binding.dataset);
    expect(omitted.accountStatus.connection?['writer_epoch'], 316);
    expect(omitted.serverTime, DateTime.utc(2026, 11, 27, 0, 52, 17, 450));
    (raw['connection'] as Map)['connection_id'] = _binding.connection;
    final explicit = await read(
      () async => http.Response(jsonEncode(raw), 200),
    );
    expect(explicit.digest, omitted.digest);
    expect(requests, hasLength(2));
  });

  test('applicable required notice still refuses reconfirmation', () async {
    final raw = _productionStatus();
    ((raw['client_notice'] as Map)['min_version'] as Map)['mobile'] = '3.0.0';
    await expectLater(
      read(() async => http.Response(jsonEncode(raw), 200)),
      throwsA(isA<ReconfirmationStatusRejected>()),
    );
  });

  test('reconfirmation diagnostic only records fixed failure codes', () {
    final lines = <String>[];
    final original = RuntimeDiagnostics.sink;
    RuntimeDiagnostics.sink = lines.add;
    addTearDown(() => RuntimeDiagnostics.sink = original);
    const error = AuthFenceWait('unsanitized context');
    ReconfirmationResult.fromFailure(
      error,
    ).report(ReconfirmationStage.confirmExchange, error: error);
    const ReconfirmationResult(
      ReconfirmationOutcome.saved,
    ).report(ReconfirmationStage.confirmCommit);
    const ReconfirmationResult(
      ReconfirmationOutcome.cancelled,
    ).report(ReconfirmationStage.confirmKakao);
    final line = lines.single;
    final record = jsonDecode(line.substring('SR_U2 '.length)) as Map;
    expect(record['event'], 'reconfirmation');
    expect(record['phase'], 'confirmExchange');
    expect(record['code'], 'auth_fence');
    expect(
      record.keys,
      unorderedEquals([
        'v',
        'pid',
        'source',
        'seq',
        'event',
        'stage',
        'phase',
        'code',
      ]),
    );
  });

  test(
    'omitted or explicit matching ID requires a separate actual scoped request',
    () async {
      final raw = _response();
      final first = await read(() async => http.Response(jsonEncode(raw), 200));
      (raw['connection'] as Map)['connection_id'] = _binding.connection;
      final second = await read(
        () async => http.Response(jsonEncode(raw), 200),
      );
      expect(first.connection, _binding.connection);
      expect(second.digest, first.digest);
      expect(requests.length, 2);
      for (final request in requests) {
        expect(request.method, 'POST');
        expect(request.followRedirects, isFalse);
        expect(
          request.url,
          Uri.parse(
            'https://fixture.example/functions/v1/community-account/status',
          ),
        );
        expect(request.headers['Authorization'], 'Bearer fixture-bearer');
        expect(request.headers['X-Client-Version'], '2.7.8');
        expect(jsonDecode(request.body), {
          'protocol': 1,
          'connection_id': _binding.connection,
        });
      }
    },
  );

  test(
    'ordinary renewal requires a scoped live response to accept an omitted ID',
    () async {
      final client = CommunityAccountClient(
        supabaseUrl: 'https://fixture.example',
        publishableKey: 'fixture',
        client: MockClient(
          (_) async => http.Response(jsonEncode(_productionStatus()), 200),
        ),
      );
      bool matches(CommunityAccountStatus response, {String? dataset}) =>
          response.confirmsActiveWriter(
            connectionId: _binding.connection,
            dataset: dataset ?? _binding.dataset,
            writerEpoch: _binding.epoch,
            ownerFingerprint: normalContributor(_binding.owner),
            consentGrant: _binding.grant,
            policyVersion: _binding.policy,
            policyHash: _binding.policyHash,
          );
      expect(
        matches(
          await client.status(
            accessToken: 'fixture',
            connectionId: _binding.connection,
          ),
        ),
        isFalse,
      );
      final live = await client.status(
        accessToken: 'fixture',
        connectionId: _binding.connection,
        liveConnectionProof: true,
      );
      expect(matches(live), isTrue);
      expect(matches(live, dataset: 'other'), isFalse);
    },
  );

  test(
    'scoped renewal checks epoch and dataset with an explicit connection ID',
    () async {
      final raw = _productionStatus();
      final connection = raw['connection'] as Map;
      connection['connection_id'] = _binding.connection;
      final client = CommunityAccountClient(
        supabaseUrl: 'https://fixture.example',
        publishableKey: 'fixture',
        client: MockClient((_) async => http.Response(jsonEncode(raw), 200)),
      );
      Future<bool> matches({bool live = true}) async =>
          (await client.status(
            accessToken: 'fixture',
            connectionId: _binding.connection,
            liveConnectionProof: live,
          )).confirmsActiveWriter(
            connectionId: _binding.connection,
            dataset: _binding.dataset,
            writerEpoch: _binding.epoch,
            ownerFingerprint: normalContributor(_binding.owner),
            consentGrant: _binding.grant,
            policyVersion: _binding.policy,
            policyHash: _binding.policyHash,
          );
      expect(await matches(), isTrue);
      expect(await matches(live: false), isFalse);
      connection['connection_id'] = 'other';
      expect(await matches(), isFalse);
      connection['connection_id'] = _binding.connection;
      connection['writer_epoch'] = _binding.epoch + 1;
      expect(await matches(), isFalse);
      connection['writer_epoch'] = _binding.epoch;
      (raw['official_account'] as Map)['dataset_key'] = 'other';
      expect(await matches(), isFalse);
    },
  );

  test('writer proof never consumes the 30-second status cache', () async {
    final sent = <http.Request>[];
    final client = CommunityAccountClient(
      supabaseUrl: 'https://fixture.example',
      publishableKey: 'fixture',
      statusReads: StatusReadCache(now: () => DateTime.utc(2026, 11, 29)),
      client: MockClient((request) async {
        sent.add(request);
        return http.Response(jsonEncode(_productionStatus()), 200);
      }),
    );
    Future<void> read(bool live) => client.status(
      accessToken: 'synthetic', connectionId: _binding.connection,
      liveConnectionProof: live,
    );
    await read(false);
    await read(false);
    expect(sent, hasLength(1));
    await read(true);
    await read(true);
    expect(sent, hasLength(3));
    for (final request in sent.skip(1)) {
      expect(jsonDecode(request.body)['connection_id'], _binding.connection);
      expect(request.headers['cache-control'], 'no-cache, no-store');
      expect(request.followRedirects, isFalse);
    }
  });

  test('scoped account status refuses aged HTTP 200 and redirects', () async {
    for (final (code, headers) in [
      (200, {'age': '1'}),
      (302, {'location': 'https://fixture.example/other'}),
    ]) {
      var submitted = 0;
      final client = CommunityAccountClient(
        supabaseUrl: 'https://fixture.example',
        publishableKey: 'fixture',
        statusReads: StatusReadCache(),
        client: MockClient((request) async {
          submitted++;
          expect(request.followRedirects, isFalse);
          expect(request.headers['cache-control'], 'no-cache, no-store');
          return http.Response(jsonEncode(_productionStatus()), code, headers: headers);
        }),
      );
      await expectLater(client.status(
        accessToken: 'fixture',
        connectionId: _binding.connection,
        liveConnectionProof: true,
      ), throwsA(isA<CommunityAccountError>()), reason: 'HTTP $code $headers');
      expect(submitted, 1);
    }
  });

  final mutations = <String, void Function(Map<String, Object?>)>{
    'conflicting connection': (r) =>
        (r['connection'] as Map)['connection_id'] = 'other',
    'null explicit connection ID': (r) =>
        (r['connection'] as Map)['connection_id'] = null,
    'unscoped status': (r) => r['connection'] = null,
    'other account': (r) => (r['account'] as Map)['fingerprint'] = 'other',
    'different dataset': (r) =>
        (r['official_account'] as Map)['dataset_key'] = 'other',
    'conflicting connection dataset': (r) =>
        (r['connection'] as Map)['dataset_key'] = 'other',
    'null connection dataset': (r) =>
        (r['connection'] as Map)['dataset_key'] = null,
    'different writer epoch': (r) =>
        (r['connection'] as Map)['writer_epoch'] = 4,
    'different source': (r) =>
        (r['connection'] as Map)['source_mode'] = 'server',
    'not bound to bearer': (r) =>
        (r['connection'] as Map)['bound_to_current_session'] = false,
    'consent changed': (r) => (r['consent'] as Map)['grant_id'] = 'other',
    'missing permissions': (r) => r.remove('upload_allowed'),
    'ownership control missing': (r) => r.remove('account_upload'),
    'ownership blocked': (r) =>
        (r['account_upload'] as Map).addAll(<String, String?>{
          'state': 'blocked',
          'reason': 'ownership_conflict',
          'inquiry_id': 'OB1-AAAAAAAAAAAAAAAAAAAAAAAAAA',
          'blocked_at': '2026-10-01T00:00:00Z',
        }),
    'paused': (r) => (r['ingest'] as Map)['paused'] = true,
    'stopped': (r) => (r['ingest'] as Map)['contracts'] = <int>[],
    'sanction': (r) =>
        (r['account'] as Map)['hidden_reason'] = ['challenge_sanction'],
    'recovery required': (r) =>
        (r['account'] as Map)['recovery_required'] = true,
    'server update required': (r) => r['client_requirement'] = {
      'min_version': {'mobile': '3.0'},
    },
    'upload denied for another reason': (r) =>
        ((r['upload_allowed'] as Map)['can_upload_batch'] as Map)['code'] =
            'writer_superseded',
  };
  for (final entry in mutations.entries) {
    test('rejects ${entry.key}', () async {
      final raw = _response();
      entry.value(raw);
      await expectLater(
        read(() async => http.Response(jsonEncode(raw), 200)),
        throwsException,
      );
      expect(requests, hasLength(1));
    });
  }

  for (final code in [401, 429, 503]) {
    test('HTTP $code supplies no confirmation evidence', () async {
      await expectLater(
        read(() async => http.Response('{}', code)),
        throwsA(
          isA<CommunityAccountError>().having(
            (e) => e.httpStatus,
            'status',
            code,
          ),
        ),
      );
    });
  }

  test('cache age on HTTP 200 cannot supply confirmation evidence', () async {
    await expectLater(
      read(
        () async =>
            http.Response(jsonEncode(_response()), 200, headers: {'age': '5'}),
      ),
      throwsA(isA<ReconfirmationStatusRejected>()),
    );
    expect(requests.single.headers['Cache-Control'], 'no-cache, no-store');
  });

  test('offline response supplies no confirmation evidence', () async {
    await expectLater(
      read(() async => throw const SocketException('fixture')),
      throwsA(isA<CommunityAccountError>()),
    );
  });

  test(
    'a cancelled request never submits even when HTTP could return cached success',
    () async {
      await expectLater(
        read(
          () async => http.Response(jsonEncode(_response()), 200),
          current: () async => false,
        ),
        throwsA(isA<CommunityAccountError>()),
      );
      expect(requests, isEmpty);
    },
  );

  test('timed-out attempt cannot accept its later actual 200', () async {
    final lateReply = Completer<http.Response>();
    late Future<http.Response> actual;
    await expectLater(
      read(
        () => lateReply.future,
        onActual: (f) => actual = f,
        timeout: const Duration(milliseconds: 10),
      ),
      throwsA(
        isA<CommunityAccountError>().having((e) => e.code, 'code', 'timeout'),
      ),
    );
    lateReply.complete(http.Response(jsonEncode(_response()), 200));
    expect((await actual).statusCode, 200);
    expect(requests, hasLength(1));
  });

  group('stored GoTrue session', () {
    const member = 12345;
    final config = CommunityAuthConfig.validate(
      url: 'https://fixture.example',
      key: 'fixture-key',
    );
    const sessionId = 'be24186f-12bf-4fe3-b8bb-be42d145cd8a';
    String token(String suffix, {String session = sessionId}) {
      final claims = {
        'iss': '${config.supabaseUrl}/auth/v1',
        'sub': _binding.owner,
        'session_id': session,
        'exp': 1900000000,
      };
      return 'header.${base64UrlEncode(utf8.encode(jsonEncode(claims)))}.$suffix';
    }

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            AuthSessionWriterLatch.channel,
            (_) async => true,
          );
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(AuthSessionWriterLatch.channel, null);
    });

    for (final newSession in [false, true]) {
      test(
        newSession
            ? 'refresh with a different session never replaces the stored bearer'
            : '401 refresh preserves the same session and repeats the user check',
        () async {
          final old = token('old');
          final next = token(
            'next',
            session: newSession
                ? '617fd450-8213-4ce5-a52b-ed974297e559'
                : sessionId,
          );
          final stored = jsonEncode({
            'v': 1,
            'state': 'active',
            'user_id': _binding.owner,
            'kakao_id': '$member',
            'connected_at': '2026-11-26T00:00:00Z',
            'access_token': old,
            'refresh_token': 'old-refresh',
            'expires_at': 1900000000,
          });
          FlutterSecureStorage.setMockInitialValues({
            CommunityAuthService.sessionKey: stored,
          });
          final directOwner = DirectKakaoOwner(
            backend: FakeDirectKakaoBackend(memberId: member),
            nativeAppKey: 'fixture',
          );
          final direct = (await directOwner.authenticateCandidate(
            chooseMethod: (_) async => KakaoLoginMethod.account,
            current: () => true,
          ))!;
          final sent = <String>[];
          final client = MockClient((request) async {
            final path = request.url.path;
            final bearer = request.headers['Authorization'];
            sent.add(path);
            if (path.endsWith('/user')) {
              expect(bearer, anyOf('Bearer $old', 'Bearer $next'));
              return http.Response(
                jsonEncode({
                  'id': _binding.owner,
                  'identities': [
                    {
                      'provider': 'kakao',
                      'identity_data': {'sub': '$member'},
                    },
                  ],
                }),
                200,
              );
            }
            if (path.endsWith('/token')) {
              expect(
                request.url.queryParameters['grant_type'],
                'refresh_token',
              );
              expect(jsonDecode(request.body)['refresh_token'], 'old-refresh');
              return http.Response(
                jsonEncode({
                  'access_token': next,
                  'refresh_token': 'next-refresh',
                  'expires_in': 3600,
                }),
                200,
              );
            }
            expect(path, '/functions/v1/community-account/status');
            if (bearer == 'Bearer $old') return http.Response('{}', 401);
            expect(bearer, 'Bearer $next');
            const storage = FlutterSecureStorage();
            final active = jsonDecode((await storage.read(key: CommunityAuthService.sessionKey))!) as Map;
            await storage.write(key: CommunityAuthService.sessionKey, value: jsonEncode({
              ...active, 'access_token': token('during-response'),
            }));
            return http.Response(jsonEncode(_response()), 200);
          });
          final auth = CommunityAuthService(config: config, client: client);
          final pending = auth.readReconfirmationStatus(
            login: LegacyOwnerLogin.read(stored, config)!,
            direct: direct,
            binding: _binding,
            current: () async => true,
          );
          final after = const FlutterSecureStorage();
          if (newSession) {
            await expectLater(pending, throwsA(isA<AuthFenceWait>()));
            expect(
              await after.read(key: CommunityAuthService.sessionKey),
              stored,
            );
            expect(sent, [
              '/auth/v1/user',
              '/functions/v1/community-account/status',
              '/auth/v1/token',
            ]);
          } else {
            final proof = await pending;
            expect(await proof.sessionCurrent(), isTrue);
            expect(proof.status.connection, _binding.connection);
            final current =
                jsonDecode(
                      (await after.read(key: CommunityAuthService.sessionKey))!,
                    )
                    as Map;
            expect(current['access_token'], token('during-response'));
            expect(current['refresh_token'], 'next-refresh');
            expect(current['login_instance'], isNull);
            Future<void> replaceBearer(String bearer) => after.write(
              key: CommunityAuthService.sessionKey,
              value: jsonEncode({...current, 'access_token': bearer}),
            );
            await replaceBearer(token('rotated'));
            expect(await proof.sessionCurrent(), isTrue);
            await replaceBearer(token('other', session: '617fd450-8213-4ce5-a52b-ed974297e559'));
            expect(await proof.sessionCurrent(), isFalse);
            expect(sent, [
              '/auth/v1/user',
              '/functions/v1/community-account/status',
              '/auth/v1/token',
              '/auth/v1/user',
              '/functions/v1/community-account/status',
            ]);
          }
        },
      );
    }
  });
}
