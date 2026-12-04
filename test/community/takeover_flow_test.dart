import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/attestation/attestation_issue.dart';
import 'package:safetyreport/community/attestation/session_contract.dart';
import 'package:safetyreport/community/attestation/takeover_proof.dart';
import 'package:safetyreport/community/capture/reconnect_outbox.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/gate/community_gate.dart';
import 'package:safetyreport/community/sharing/first_share_confirmation.dart';
import 'package:safetyreport/community/upload/share_upload_service.dart';
import 'package:safetyreport/community/v3/canonical.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/services/community_auth_service.dart';
import 'package:safetyreport/widgets/writer_reconnect_notice.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/pump_until.dart';
import 'attestation_handshake_test.dart' show Provider;
import 'fake_account.dart';

const _owner = '10000000-0000-4000-8000-000000000001';
const _challenge = '10000000-0000-4000-8000-000000000002';
const _key = '10000000-0000-4000-8000-000000000003';
const _oldWriter = '20000000-0000-4000-8000-000000000001';
const _newWriter = '20000000-0000-4000-8000-000000000002';
const _pendingKey = 'community_takeover_pending_v1:$_owner';
const _storage = FlutterSecureStorage();

class _Auth extends BoundWriterAuthFixture {
  @override
  Future<String?> sessionUserId() async => _owner;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfiNoIsolate;

  final dataset = datasetKeyForOfficialId('official-fixture');
  late Directory dir;
  late CommunityStore store;
  late _Auth auth;
  late Provider provider;
  late CommunityGate gate;
  late http.Client httpClient;
  late List<String> calls;
  late List<Map<String, Object?>> registrations;
  late Map<String, Object?> nonce;
  late int proofHttpStatus;
  late String proofCode;
  late String? proofReason;
  late int registerStatus;
  late int receiptProtocol;
  late String registerCode;
  late String? corruptProofField;
  late bool committed;
  late bool loseReceipt;
  late bool loseStatus;
  late int loseStatusHttp;
  late bool superseded;
  late String target;
  late String grant;
  late String official;
  late Future<void> Function()? duringProof;
  late FirstShareConfirmation? confirmation;

  http.Response response(Map<String, Object?> body, [int status = 200]) =>
      http.Response.bytes(
        utf8.encode(jsonEncode(body)),
        status,
        headers: {'content-type': 'application/json'},
      );

  CommunityGate openGate() => CommunityGate(
    config: testAuthConfig(),
    auth: auth,
    store: store,
    httpClient: httpClient,
    configStatus: () => 'ok',
    appMode: () => 'standalone',
    checkDataOwner: ownerOk,
    officialAccountId: () async => official,
    deviceLabel: () => ' 시험   e\u0301 ',
    platformName: () => 'android',
    takeoverProofForTest:
        ({
          required store,
          required owner,
          required authGeneration,
          required dataset,
          required binding,
          required current,
        }) => acquireTakeoverProof(
          store: store,
          config: testAuthConfig(),
          accessToken: auth.tokenResult!,
          owner: owner,
          authGeneration: authGeneration,
          dataset: dataset,
          binding: binding,
          current: current,
          client: httpClient,
          provider: provider,
          cloudProjectNumber: 1,
        ),
  );

  Future<String?> remember(String? prior) async {
    if (prior != null) {
      confirmation = await FirstShareConfirmation.read(store);
      expect(confirmation?.id, prior);
      return prior;
    }
    confirmation = await FirstShareConfirmation.remember(
      store,
      ShareUploadScope(
        projectNamespace: 'test',
        ownerId: _owner,
        datasetKey: dataset,
        localDatasetId: await store.localDatasetId(),
        consentGrantId: grant,
      ),
      login: 'fixture-login',
      current: () => true,
    );
    return confirmation!.id;
  }

  Future<WriterConflict> prepare() async {
    final expected = await gate.prepareTakeoverTarget();
    expect(expected, isNotNull, reason: gate.notice);
    return expected!;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('takeover-flow-');
    store = await CommunityStore.open(
      scopeRoot: '${dir.path}/scope',
      path: '${dir.path}/community.db',
      factory: databaseFactoryFfiNoIsolate,
    );
    auth = _Auth();
    provider = Provider();
    calls = [];
    registrations = [];
    nonce = {};
    proofHttpStatus = registerStatus = 200;
    proofCode = registerCode = '';
    receiptProtocol = 3;
    corruptProofField = null;
    proofReason = null;
    committed = loseReceipt = loseStatus = superseded = false;
    loseStatusHttp = 503;
    target = takeoverFixtureTarget;
    grant = 'grant-1';
    official = 'official-fixture';
    duringProof = null;
    confirmation = null;
    FlutterSecureStorage.setMockInitialValues({
      CommunityGate.connectionStorageKey: jsonEncode({
        'connection_id': _oldWriter,
        'connection_secret': 'old-test-secret',
        'dataset_key': dataset,
        'writer_epoch': 2,
      }),
    });
    httpClient = MockClient((request) async {
      final action = request.url.path.split('/').last;
      calls.add(action);
      final body = (jsonDecode(request.body) as Map).cast<String, Object?>();
      switch (action) {
        case 'status':
          final queried = body['connection_id'];
          final beforeCommit = !committed || queried == _oldWriter;
          if (queried == _newWriter) {
            expect(request.headers['cache-control'], 'no-cache, no-store');
            if (loseStatus) {
              return response({
                'error': {'code': loseStatusHttp == 409 ? 'conflict' : 'busy'},
              }, loseStatusHttp);
            }
          }
          return response(
            statusJson(grantId: grant)
              ..['official_account'] = {'dataset_key': dataset}
              ..['active_writer'] = beforeCommit || superseded
                  ? {'target_token': target}
                  : null
              ..['connection'] = queried == null
                  ? null
                  : {
                      'connection_id': queried,
                      'dataset_key': dataset,
                      'writer_epoch': beforeCommit ? 2 : 3,
                      'bound_to_current_session': true,
                      'status': beforeCommit || superseded
                          ? 'superseded'
                          : 'active',
                    },
          );
        case 'nonce':
          nonce = body;
          return response({
            'protocol': 3,
            'challenge_id': _challenge,
            'key_id': _key,
            'request_hash': 'A' * 43,
            'key_fingerprint': sha256
                .convert(utf8.encode(canonicalV3(provider.jwk)))
                .toString(),
          });
        case 'session':
          await duringProof?.call();
          if (proofHttpStatus != 200) {
            return response({
              'error': {
                'code': proofCode,
                'reason_code': ?proofReason,
                'retryable': proofHttpStatus != 403,
              },
            }, proofHttpStatus);
          }
          final proof = takeoverProofJson(
            dataset,
            (nonce['takeover_binding'] as Map).cast<String, Object?>(),
          );
          if (corruptProofField case final field?) proof[field] = 'f' * 64;
          return response(proof);
        case 'connections':
          expect(body['takeover'], true);
          expect(await _storage.read(key: _pendingKey), isNotNull);
          registrations.add(body);
          if (registerStatus != 200) {
            return response({
              'error': {
                'code': registerCode,
                if (registerCode == 'writer_conflict')
                  'active_writer': {'target_token': 'b' * 64},
                if (registerCode == 'attestation_failed')
                  'reason_code': 'device_integrity_failed',
              },
            }, registerStatus);
          }
          committed = true;
          if (loseReceipt) {
            throw http.ClientException('synthetic response loss');
          }
          return response({
            'protocol': receiptProtocol,
            'connection_id': _newWriter,
            'writer_epoch': 3,
          });
        default:
          return response({
            'error': {'code': 'unexpected_route'},
          }, 404);
      }
    });
    gate = openGate();
    await gate.refreshNow();
    expect(gate.writerSuperseded, isTrue);
  });

  tearDown(() async {
    gate.dispose();
    httpClient.close();
    await CommunityStore.closeForTest(store.path);
    await dir.delete(recursive: true);
  });

  for (final (status, code, reason, message) in [
    (403, 'attestation_failed', 'device_integrity_failed', '통과하지 못했어요'),
    (503, 'attestation_unavailable', 'attestation_temporary', '지금은 할 수 없어요'),
    (429, 'rate_limited', null, '요청이 너무 많아요'),
  ]) {
    test(
      'attestation HTTP $status preserves connection, outbox and intent',
      () async {
        await remember(null);
        final before = await store.meta(firstShareConfirmationKey);
        final saved = await _storage.read(
          key: CommunityGate.connectionStorageKey,
        );
        final outbox = await store.db.query('outbox');
        proofHttpStatus = status;
        proofCode = code;
        proofReason = reason;
        final result = await gate.requestTakeoverOutcome(
          expected: await prepare(),
          onBeforeSend: (_) async => fail('recorded intent before proof'),
        );
        expect(
          result,
          TakeoverOutcome.rejectedBeforeCommit,
          reason: gate.notice,
        );
        expect(calls, containsAllInOrder(['nonce', 'session']));
        expect(registrations, isEmpty);
        expect(
          await _storage.read(key: CommunityGate.connectionStorageKey),
          saved,
        );
        expect(await store.db.query('outbox'), outbox);
        expect(await store.meta(reconnectOutboxKey), isNull);
        expect(await store.meta(firstShareConfirmationKey), before);
        expect(await _storage.read(key: _pendingKey), isNull);
        expect(gate.notice, contains(message));
        expect((await AttestationIssueStore.load(_owner))?.code, code);
      },
    );
  }

  test(
    'nonce binds exact registration fields and active status precedes activation',
    () async {
      expect(
        await gate.requestTakeoverOutcome(
          expected: await prepare(),
          onBeforeSend: remember,
        ),
        TakeoverOutcome.succeeded,
        reason: gate.notice,
      );
      final registered = registrations.single;
      final binding = nonce['takeover_binding'] as Map;
      expect(nonce['purpose'], 'takeover');
      expect(nonce['account_id'], _owner);
      expect(nonce['dataset_key'], dataset);
      for (final key in ['connection_id', 'policy_version', 'policy_sha256']) {
        expect(nonce, contains(key));
        expect(nonce[key], isNull);
      }
      expect(registered['protocol'], 3);
      expect(registered['proof_id'], '10000000-0000-4000-8000-000000000004');
      for (final field in [
        'attempt_id',
        'expected_writer_token',
        'source_app',
        'source_mode',
        'platform',
        'device_label',
      ]) {
        expect(registered[field], binding[field], reason: field);
      }
      expect(registered['device_label'], '시험 é');
      final secret = registered['connection_secret'] as String;
      expect(base64Url.decode(base64Url.normalize(secret)), hasLength(32));
      expect(
        binding['connection_secret_sha256'],
        sha256.convert(utf8.encode(secret)).toString(),
      );
      expect(jsonEncode(nonce), isNot(contains(secret)));
      expect(
        calls,
        containsAllInOrder(['nonce', 'session', 'connections', 'status']),
      );
      expect((await store.activeContext())?['connection_id'], _newWriter);
      expect(await _storage.read(key: _pendingKey), isNull);
    },
  );

  test(
    'proof bound to a different writer is rejected before registration',
    () async {
      corruptProofField = 'expected_writer_token';
      expect(
        await gate.requestTakeoverOutcome(expected: await prepare()),
        TakeoverOutcome.rejectedBeforeCommit,
      );
      expect(registrations, isEmpty);
      expect(await _storage.read(key: _pendingKey), isNull);
    },
  );

  test('strict proof parser rejects malformed or inconsistent fields', () {
    final valid = takeoverProofJson('d' * 64, {
      'attempt_id': '40000000-0000-4000-8000-000000000001',
      'expected_writer_token': takeoverFixtureTarget,
    });
    expect(IssuedTakeoverProof.fromJson(valid).expiresAt.isUtc, isTrue);
    const invalid = {
      'protocol': 3.0,
      'purpose': 'consent',
      'proof_id': 'wrong-id',
      'account_id': null,
      'dataset_key': 'too-short',
      'attempt_id': '40000000-0000-1000-8000-000000000001',
      'expected_writer_token': 'too-short',
      'challenge_id': 'wrong-id',
      'key_id': 'wrong-id',
      'issued_at': '2026-11-32T00:00:00Z',
      'expires_at': '2026-12-02T00:00:00Z',
    };
    for (final entry in invalid.entries) {
      expect(
        () => IssuedTakeoverProof.fromJson({...valid, entry.key: entry.value}),
        throwsFormatException,
        reason: entry.key,
      );
    }
  });

  test(
    'a protocol 1 response is ambiguous and never activates the connection',
    () async {
      receiptProtocol = 1;
      expect(
        await gate.requestTakeoverOutcome(expected: await prepare()),
        TakeoverOutcome.ambiguousAfterSend,
      );
      expect(registrations.single['protocol'], 3);
      expect(await store.activeContext(), isNull);
      expect(await _storage.read(key: _pendingKey), isNotNull);
    },
  );

  test(
    'definite writer conflict clears the attempt and publishes the latest target',
    () async {
      registerStatus = 409;
      registerCode = 'writer_conflict';
      expect(
        await gate.requestTakeoverOutcome(expected: await prepare()),
        TakeoverOutcome.rejectedBeforeCommit,
      );
      expect(
        registrations.single['expected_writer_token'],
        takeoverFixtureTarget,
      );
      expect(gate.writerConflict?.targetToken, 'b' * 64);
      expect(await _storage.read(key: _pendingKey), isNull);
      expect(await store.activeContext(), isNull);
    },
  );

  test('status 409 after the server committed stays ambiguous, not rejected', () async {
    loseStatus = true;
    loseStatusHttp = 409;
    expect(
      await gate.requestTakeoverOutcome(
        expected: await prepare(),
        onBeforeSend: remember,
      ),
      TakeoverOutcome.ambiguousAfterSend,
    );
    expect(gate.notice, takeoverCheckingMessage);
    expect(registrations, hasLength(1));
    expect(await _storage.read(key: _pendingKey), isNotNull);
    expect(await store.activeContext(), isNull);
  });

  test('takeoverFailureText words by outcome, not by whichever notice is left', () async {
    registerStatus = 409;
    registerCode = 'writer_conflict';
    await gate.requestTakeoverOutcome(expected: await prepare());
    expect(gate.notice, isNotNull);
    expect(gate.notice, isNot(takeoverCheckingMessage));
    expect(
      takeoverFailureText(TakeoverOutcome.ambiguousAfterSend, gate, 'fb'),
      takeoverCheckingMessage,
    );
    for (final other in [
      TakeoverOutcome.rejectedBeforeCommit,
      TakeoverOutcome.scopeChanged,
      TakeoverOutcome.superseded,
      null,
    ]) {
      expect(takeoverFailureText(other, gate, 'fb'), gate.notice);
    }
  });

  testWidgets('reconnect banner says checking after the server committed', (
    tester,
  ) async {
    loseStatus = true;
    loseStatusHttp = 409;
    await tester.runAsync(prepare);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: WriterReconnectNotice(gate: gate)),
      ),
    );
    await tester.tap(find.text(WriterReconnectNotice.button));
    await pumpUntil(
      tester,
      () => find.text('취소').evaluate().isNotEmpty,
      reason: 'target confirmed',
    );
    await tester.tap(find.text('다시 연결'));
    await pumpUntil(
      tester,
      () => find.text(takeoverCheckingMessage).evaluate().isNotEmpty,
      reason: 'checking text',
    );
    expect(find.textContaining('다시 연결하지 못했어요'), findsNothing);
  });

  for (final failure in ['receipt', 'status', 'superseded']) {
    test('cold restart recovers the same request after $failure', () async {
      final expected = await prepare();
      loseReceipt = failure != 'status';
      loseStatus = failure == 'status';
      expect(
        await gate.requestTakeoverOutcome(
          expected: expected,
          onBeforeSend: remember,
        ),
        TakeoverOutcome.ambiguousAfterSend,
        reason: gate.notice,
      );
      expect(await _storage.read(key: _pendingKey), isNotNull);
      final id = confirmation!.id;
      expect((await FirstShareConfirmation.read(store))?.id, id);
      expect(await store.activeContext(), isNull);
      gate.dispose();
      gate = openGate();
      loseReceipt = loseStatus = false;
      if (failure == 'superseded') {
        superseded = true;
        target = 'b' * 64;
      }
      await gate.refreshNow();
      final outcome = await gate.requestTakeoverOutcome(
        expected: await prepare(),
        onBeforeSend: remember,
      );
      expect(
        outcome,
        superseded ? TakeoverOutcome.superseded : TakeoverOutcome.succeeded,
        reason: gate.notice,
      );
      expect(registrations, hasLength(2));
      expect(registrations.first, registrations.last);
      expect(provider.tokens, 1);
      expect((await FirstShareConfirmation.read(store))?.id, id);
      expect(await _storage.read(key: _pendingKey), isNull);
      if (superseded) {
        expect(await store.activeContext(), isNull);
        expect(gate.writerConflict?.targetToken, target);
      } else {
        expect((await store.activeContext())?['connection_id'], _newWriter);
      }
    });
  }

  for (final scope in ['writer', 'account', 'official', 'consent', 'dialog']) {
    test('scope change during $scope sends no registration', () async {
      final expected = await prepare();
      switch (scope) {
        case 'writer':
          duringProof = () async => target = 'b' * 64;
        case 'account':
          duringProof = () async =>
              auth.setPhase(CommunityAccountPhase.disconnected);
        case 'official':
          duringProof = () async => official = 'another-account';
        case 'consent':
          duringProof = () async => grant = 'another-grant';
        case 'dialog':
          official = 'another-account';
      }
      final outcome = await gate.requestTakeoverOutcome(
        expected: expected,
        onBeforeSend: (_) async => fail('stale scope recorded intent'),
      );
      expect(outcome, TakeoverOutcome.scopeChanged, reason: gate.notice);
      expect(registrations, isEmpty);
      expect(await _storage.read(key: _pendingKey), isNull);
      expect(await store.meta(reconnectOutboxKey), isNull);
      if (scope == 'dialog') expect(provider.tokens, 0);
    });
  }

  test(
    'shared lease blocks takeover without touching the common pending exchange',
    () async {
      const common = SecureAttestationPending();
      await common.save('upload', {'request': 'existing-upload-progress'});
      expect(
        await store.acquireLease(
          'v3-attestation',
          'test-upload',
          const Duration(minutes: 5),
        ),
        true,
      );
      expect(
        await gate.requestTakeoverOutcome(expected: await prepare()),
        TakeoverOutcome.rejectedBeforeCommit,
      );
      expect(provider.tokens, 0);
      expect(calls, isNot(contains('nonce')));
      expect(registrations, isEmpty);
      expect(await _storage.read(key: takeoverAttestationPendingKey), isNull);
      expect(await common.load('upload'), {
        'request': 'existing-upload-progress',
      });
      await store.releaseLease('v3-attestation', 'test-upload');
      expect(
        await gate.requestTakeoverOutcome(expected: await prepare()),
        TakeoverOutcome.succeeded,
      );
      expect(await common.load('upload'), {
        'request': 'existing-upload-progress',
      });
    },
  );

  testWidgets('cancelling reconnect sends neither proof nor registration', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: WriterReconnectNotice(gate: gate)),
      ),
    );
    await tester.tap(find.text(WriterReconnectNotice.button));
    await pumpUntil(
      tester,
      () => find.text('취소').evaluate().isNotEmpty,
      reason: 'reconnect dialog',
    );
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(provider.tokens, 0);
    expect(calls, isNot(contains('nonce')));
    expect(registrations, isEmpty);
    expect(gate.writerSuperseded, isTrue);
  });

  for (final (status, code, message) in [
    (403, 'attestation_failed', '통과하지 못했어요'),
    (426, 'client_upgrade_required', '최신 버전으로 업데이트'),
  ]) {
    testWidgets('reconnect banner shows $code', (tester) async {
      registerStatus = status;
      registerCode = code;
      await tester.runAsync(prepare);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: WriterReconnectNotice(gate: gate)),
        ),
      );
      await tester.tap(find.text(WriterReconnectNotice.button));
      await pumpUntil(
        tester,
        () => find.text('취소').evaluate().isNotEmpty,
        reason: 'target confirmed',
      );
      await tester.tap(find.text('다시 연결'));
      await pumpUntil(
        tester,
        () => find.textContaining(message).evaluate().isNotEmpty,
        reason: code,
      );
      expect(find.textContaining(message), findsOneWidget);
      expect(registrations, hasLength(1));
      expect(
        await tester.runAsync(() => _storage.read(key: _pendingKey)),
        isNull,
      );
    });
  }
}
