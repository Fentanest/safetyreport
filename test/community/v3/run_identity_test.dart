import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:community_attestation/community_attestation.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/attestation/handshake.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/run_identity.dart';
import '../../../contracts/community-ingest-v3/runtime/canonical.dart';

class _Provider implements AttestationProvider {
  final Map<String, Object?> jwk = const {
    'kty': 'EC',
    'crv': 'P-256',
    'x': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    'y': 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB',
  };
  @override
  Future<Map<String, Object?>> key() async => {'public_key_jwk': jwk};
  @override
  Future<Uint8List> sign(Uint8List bytes) async => bytes;
  @override
  Future<String> token(
          {required int cloudProjectNumber,
          required String requestHash}) async =>
      'synthetic-token';
}

class _PendingStore implements AttestationPendingStore {
  Map<String, Object?>? request;
  @override
  Future<Map<String, Object?>?> load(String scope) async => request;
  @override
  Future<void> save(String scope, Map<String, Object?> r) async {
    request = Map<String, Object?>.from(r);
  }

  @override
  Future<void> clear(String scope) async {
    request = null;
  }
}

class _RejectingTransport implements AttestationTransport {
  _RejectingTransport(this.jwk);
  final Map<String, Object?> jwk;
  final sent = <Map<String, Object?>>[];
  @override
  Future<Map<String, Object?>> nonce(Map<String, Object?> request) async => {
        'protocol': 3,
        'challenge_id': '22222222-2222-4222-8222-000000000001',
        'key_id': '33333333-3333-4333-8333-333333333333',
        'request_hash': 'A' * 43,
        'key_fingerprint':
            sha256.convert(utf8.encode(canonicalV3(jwk))).toString(),
      };
  @override
  Future<Map<String, Object?>> session(Map<String, Object?> request) async {
    sent.add(Map<String, Object?>.from(request));
    throw const AttestationExchangeFailure('attestation_rejected',
        retryable: false);
  }
}

// W4 1단계: v3 lane run 레코드를 (account, dataset_key, local dataset
// identity, campaign_generation) 키로 확장하고 run_id를 영속한다.
// 같은 키 → 같은 run_id, 키가 바뀌면 새 run_id, 재시작 뒤에도 유지.
// attempt_id는 같은 session에서 같고, health와 session에 같게 들어간다.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Database db;
  late SqlV3State state;
  late CampaignRunIdResolver resolver;

  setUp(() async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('v3-run-id-');
    db = await databaseFactoryFfi.openDatabase('${dir.path}/v3.db');
    state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    resolver = SqlV3RunIdResolver(state);
  });

  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  Future<Database> reopen() async {
    await db.close();
    db = await databaseFactoryFfi.openDatabase('${dir.path}/v3.db');
    state = SqlV3State(db, 'owner/dataset/local');
    await state.initialize();
    resolver = SqlV3RunIdResolver(state);
    return db;
  }

  Future<String> resolve({
    String account = 'owner',
    String dataset = 'ds',
    String local = 'local',
    Object? generation,
  }) =>
      resolver.resolveRunId(
        account: account,
        datasetKey: dataset,
        localDatasetId: local,
        campaignGeneration: generation,
      );

  test('same key resolves the same run id', () async {
    expect(await resolve(), await resolve());
  });

  test('account, dataset, local or generation change issues a new run id',
      () async {
    final base = await resolve();
    expect(await resolve(account: 'other'), isNot(base));
    expect(await resolve(dataset: 'other'), isNot(base));
    expect(await resolve(local: 'other'), isNot(base));
    expect(await resolve(generation: 3), isNot(base));
  });

  test('run id survives restarts', () async {
    final before = await resolve(generation: 3);
    await reopen();
    expect(await resolve(generation: 3), before);
  });

  test('attempt id is pinned before send and linked after issuance', () async {
    const session = '11111111-1111-4111-8111-111111111111';
    const attempt = 'aaaaaaaa-1111-4111-8111-111111111111';
    // 요청 전: 세션 없이 attempt만 기록된다.
    expect(await recordSessionAttemptRequest(state, {'attempt_id': attempt}),
        attempt);
    var row =
        (await state.read('attempt_session:$attempt'))!;
    expect(row['session_id'], isNull);
    // 발급 후: 양방향으로 연결된다.
    await linkSessionAttempt(state, sessionId: session, attemptId: attempt);
    row = (await state.read('session_attempt:$session'))!;
    expect(row['attempt_id'], attempt);
    row = (await state.read('attempt_session:$attempt'))!;
    expect(row['session_id'], session);
    await reopen();
    row = (await state.read('session_attempt:$session'))!;
    expect(row['attempt_id'], attempt);
  });

  test('malformed request bodies record nothing', () async {
    expect(await recordSessionAttemptRequest(state, {}), isNull);
    expect(await recordSessionAttemptRequest(state, {'attempt_id': ''}), isNull);
    expect(await state.entries('attempt_session:'), isEmpty);
  });

  test('session attempt rows are pruned to the newest slice', () async {
    for (var i = 0; i < v3MaxSessionAttemptsKept + 5; i++) {
      await linkSessionAttempt(state,
          sessionId: 'session-$i', attemptId: 'attempt-$i');
    }
    final kept = await state.entries('session_attempt:');
    expect(kept.length, v3MaxSessionAttemptsKept);
  });

  test('health reads the same attempt id the session recorded', () async {
    const session = '11111111-1111-4111-8111-111111111111';
    const run = 'run-1';
    const attempt = 'aaaaaaaa-1111-4111-8111-111111111111';
    await linkSessionAttempt(state, sessionId: session, attemptId: attempt);
    final stored = v3CorrelationEntry(
        runId: run, sessionId: session, attemptId: attempt).toString();
    // prefs bridge round-trip shape (jsonEncode in prod, decode in health).
    expect(healthAttemptIdFromCorr(null), isNull);
    expect(healthAttemptIdFromCorr('not json'), isNull);
    expect(healthAttemptIdFromCorr('{"attempt_id": ""}'), isNull);
    // The exact stored form the v3 lane writes:
    expect(
        healthAttemptIdFromCorr(
            '{"run_id": "$run", "session_id": "$session", "attempt_id": "$attempt"}'),
        attempt);
    expect(stored, contains(attempt));
    expect(v3CorrelationPrefsKey('owner'), 'v3_corr:owner');
  });

  test('handshake body, v3 record, prefs bridge and health read agree', () async {
    // P3-B: onRequest → recordUploadSessionAttempt → v3_corr → health
    // 한 줄 연결. 거절(reject)돼도 attempt id는 전송 전에 기록된다.
    final cdir = await Directory.systemTemp.createTemp('v3-corr-chain-');
    final cstore = await CommunityStore.open(scopeRoot: '${'${cdir.path}/c.db'}.scope', 
        path: '${cdir.path}/c.db', factory: databaseFactoryFfi);
    addTearDown(() async {
      await CommunityStore.closeForTest(cstore.path);
      await cdir.delete(recursive: true);
    });
    await cstore.setMeta('local_dataset_id', 'local-1');
    final seen = <String>[];
    final provider = _Provider();
    Future<Map<String, Object?>> runHandshake() =>
        AttestationHandshake(
          provider: provider,
          transport: _RejectingTransport(provider.jwk),
          pending: _PendingStore(),
          current: () async => true,
          delay: (_) async {},
        ).run(
          onRequest: (request) async {
            final id = await recordUploadSessionAttempt(
              store: cstore,
              identity: (owner: 'owner', loginEpoch: 'e1'),
              context: const {'dataset_key': 'ds'},
              request: request,
            );
            if (id != null) seen.add(id);
          },
          nonceScope: const {
            'purpose': 'upload',
            'account_id': 'owner',
            'policy_version': 'p',
            'policy_sha256': 's',
          },
          authGeneration: 'e1',
          cloudProjectNumber: 1,
          device: const {'manufacturer': 'synthetic'},
        );
    await expectLater(runHandshake(), throwsA(isA<AttestationExchangeFailure>()));
    expect(seen, hasLength(1));
    final stored =
        (await SharedPreferences.getInstance()).getString('v3_corr:owner');
    expect(stored, isNotNull);
    expect(healthAttemptIdFromCorr(stored), seen.single);
    // 같은 키의 health 본문이 같은 값을 싣는다.
    expect(
        healthAttemptIdFromCorr(
            jsonEncode({'attempt_id': seen.single})), seen.single);
  });

  test('concurrent first resolves agree on one id (P2-C)', () async {
    final cdir = await Directory.systemTemp.createTemp('v3-resolve-race-');
    final cstore = await CommunityStore.open(scopeRoot: '${'${cdir.path}/c.db'}.scope', 
        path: '${cdir.path}/c.db', factory: databaseFactoryFfi);
    addTearDown(() async {
      await CommunityStore.closeForTest(cstore.path);
      await cdir.delete(recursive: true);
    });
    const ctx = {'dataset_key': 'ds'};
    final ids = await Future.wait([
      resolveUploadRunId(store: cstore, context: ctx, owner: 'owner'),
      resolveUploadRunId(store: cstore, context: ctx, owner: 'owner'),
    ]);
    // 원자적 insert-if-absent: 동시 최초 두 실행이 같은 id를 받는다.
    expect(ids[0], ids[1]);
    expect(await resolveUploadRunId(store: cstore, context: ctx, owner: 'owner'),
        ids[0]);
  });

  test('sustained rejections keep attempt rows at the cap (P3-A)', () async {
    final cdir = await Directory.systemTemp.createTemp('v3-reject-cap-');
    final cstore = await CommunityStore.open(scopeRoot: '${'${cdir.path}/c.db'}.scope', 
        path: '${cdir.path}/c.db', factory: databaseFactoryFfi);
    addTearDown(() async {
      await CommunityStore.closeForTest(cstore.path);
      await cdir.delete(recursive: true);
    });
    await cstore.setMeta('local_dataset_id', 'local-1');
    // 발급·연결 없이 105회 연속 거절에 해당하는 pre-send 기록만 반복한다.
    for (var i = 0; i < 105; i++) {
      expect(
          await recordUploadSessionAttempt(
            store: cstore,
            identity: (owner: 'owner', loginEpoch: 'e1'),
            context: const {'dataset_key': 'ds'},
            request: {'attempt_id': 'attempt-$i'},
          ),
          'attempt-$i');
    }
    final state = SqlV3State(
        cstore.db, v3StateScope(owner: 'owner', dataset: 'ds', local: 'local-1'));
    await state.initialize();
    expect((await state.entries('attempt_session:')).length, 100);
  });
}
