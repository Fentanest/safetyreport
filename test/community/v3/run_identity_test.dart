import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/run_identity.dart';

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

  test('health reads the pinned attempt id of a rejected session', () async {
    const attempt = 'bbbbbbbb-2222-4222-8222-222222222222';
    final cdir = await Directory.systemTemp.createTemp('v3-corr-');
    final cstore = await CommunityStore.open(
        path: '${cdir.path}/c.db', factory: databaseFactoryFfi);
    addTearDown(() async {
      await CommunityStore.closeForTest(cstore.path);
      await cdir.delete(recursive: true);
    });
    await cstore.setMeta('local_dataset_id', 'local-1');
    // 발급 연결 없이 요청 시점 기록만 남는다(거절 케이스).
    // handshake onRequest → recordUploadSessionAttempt → prefs bridge →
    // healthAttemptIdFromCorr 한 줄 흐름과 같은 호출이다.
    expect(
        await recordUploadSessionAttempt(
          store: cstore,
          identity: (owner: 'owner', loginEpoch: 'e1'),
          context: const {'dataset_key': 'ds'},
          request: const {'attempt_id': attempt},
        ),
        attempt);
    final stored =
        (await SharedPreferences.getInstance()).getString('v3_corr:owner');
    expect(healthAttemptIdFromCorr(stored), attempt);
    final row = await cstore.db.query('v3_client_state',
        where: 'key=?', whereArgs: ['attempt_session:$attempt']);
    expect(row, hasLength(1));
    expect(
        (row.single['value'] as String?)?.contains('"session_id":null'),
        isTrue);
  });
}
