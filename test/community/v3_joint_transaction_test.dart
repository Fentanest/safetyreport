// M1b item6: 공통 transaction executor API — v3 state·campaign·challenge가
// 같은 트랜잭션에 참여한다. 정상 close/reopen 뒤에도 원자성이 유지된다.
// (ACK+challenge 결합 저장은 M1e에서 이 API 위에 얹는다.)
import '../support/campaign_sql_fixture.dart';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/campaign/campaign_store.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/challenge/challenge_store.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';

Map<String, Object?> challengeJson({String nonce = 'n1'}) => {
      'id': '11111111-1111-4111-8111-111111111111',
      'account_id': '22222222-2222-4222-8222-222222222222',
      'dataset_key': 'a' * 64,
      'connection_id': '33333333-3333-4333-8333-333333333333',
      'key_id': '44444444-4444-4444-8444-444444444444',
      'targets': [
        {'source_report_key': 'b' * 64, 'baseline_revision': 2},
      ],
      'comparator_version': 'community-v3-comparator-1',
      'issued_at': '2026-11-01T03:00:00Z',
      'expires_at': '2026-11-01T04:00:00Z',
      'nonce': nonce,
      'policy_epoch': 1,
      'mode': 'observe',
      'score_generation': 1,
    };

Map<String, Object?> ackWith(Object? challenge) => {
      'protocol': 3,
      'request_id': '55555555-5555-4555-8555-555555555555',
      'results': <Object?>[],
      'challenge': challenge,
    };

void main() {
  sqfliteFfiInit();
  late Directory dir;
  late String path;
  late CommunityStore store;
  final t0 = DateTime.utc(2026, 11, 1, 3);

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('v3-joint-tx-');
    path = '${dir.path}/community.db';
    store = await CommunityStore.open(scopeRoot: '$path.scope', 
        path: path, factory: databaseFactoryFfi);
    await store.setContext({
      'contributor_fingerprint': 'fp1',
      'connection_id': '33333333-3333-4333-8333-333333333333',
      'writer_epoch': 7,
      'dataset_key': 'a' * 64,
      'consent_grant_id': 'g1',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    });
    await store.setMeta('local_dataset_id', 'local-1');
  });

  tearDown(() async {
    try {
      await store.db.close();
    } catch (_) {}
    await CommunityStore.closeForTest(path);
    await dir.delete(recursive: true);
  });

  test('v3 state·campaign·challenge가 한 트랜잭션에 들어가고 정상 close/reopen 뒤에도 산다',
      () async {
    final scope = 'joint-scope';
    final key = CampaignRunKey(
      accountId: 'owner-1',
      datasetKey: 'a' * 64,
      localDatasetId: 'local-1',
      generation: 1,
    );

    await store.db.transaction((tx) async {
      // 같은 tx executor를 세 저장소에 나눠 준다 (M1b API).
      final v3 = SqlV3State(tx, scope);
      await v3.initialize();
      await v3.write('joint_probe', {'at_ms': 1});

      final campaign = campaignSqlFixture(store.db);
      await campaign.init(tx);
      final outcome =
          await campaign.observeSignal(key, now: t0, executor: tx);
      expect(outcome, CampaignSignalOutcome.acceptedNew);

      await ChallengeStore.initialize(tx);
      final challenges = ChallengeStore(tx, scope);
      final enqueued = await challenges.enqueueFromAck(
        uploadRequestId: 'up1',
        ack: ackWith(challengeJson()),
        now: t0,
      );
      expect(enqueued, isA<Enqueued>());
    });

    // 정상 close/reopen: 캐시를 비우고 DB를 닫았다가 다시 연다.
    final reopenedPath = store.path;
    await CommunityStore.closeForTest(reopenedPath);
    store = await CommunityStore.open(scopeRoot: '$reopenedPath.scope', 
        path: reopenedPath, factory: databaseFactoryFfi);

    // 세 기록이 모두 살아 있다 (부분 커밋 없음).
    final v3 = SqlV3State(store.db, scope);
    expect(await v3.read('joint_probe'), isNotNull);
    final campaign = campaignSqlFixture(store.db);
    expect(await campaign.loadRun(key, store.db), isNotNull);
    final challenges = ChallengeStore(store.db, scope);
    expect(
      (await challenges.get('11111111-1111-4111-8111-111111111111'))?.state,
      ChallengeQueueState.receivedPending,
    );
  });

  test('트랜잭션 중간 실패는 세 저장소 모두 롤백한다', () async {
    final scope = 'joint-rollback';
    const challengeId = '11111111-1111-4111-8111-111111111111';
    final key = CampaignRunKey(
      accountId: 'owner-1',
      datasetKey: 'a' * 64,
      localDatasetId: 'local-1',
      generation: 2,
    );
    // 스키마는 트랜잭션 밖에 미리 만든다 (DDL 롤백과 데이터 롤백을 분리).
    await SqlV3State(store.db, scope).initialize();
    await campaignSqlFixture(store.db).init();
    await ChallengeStore.initialize(store.db);
    await expectLater(
      store.db.transaction((tx) async {
        final v3 = SqlV3State(tx, scope);
        await v3.initialize();
        await v3.write('joint_probe', {'at_ms': 1});
        final campaign = campaignSqlFixture(store.db);
        await campaign.init(tx);
        await campaign.observeSignal(key, now: t0, executor: tx);
        final challenges = ChallengeStore(tx, scope);
        final enqueued = await challenges.enqueueFromAck(
          uploadRequestId: 'up1',
          ack: ackWith(challengeJson()),
          now: t0,
        );
        expect(enqueued, isA<Enqueued>());
        throw StateError('fail mid-transaction');
      }),
      throwsStateError,
    );
    final v3 = SqlV3State(store.db, scope);
    expect(await v3.read('joint_probe'), isNull);
    final campaign = campaignSqlFixture(store.db);
    expect(await campaign.loadRun(key, store.db), isNull);
    final challenges = ChallengeStore(store.db, scope);
    expect(await challenges.get(challengeId), isNull);
  });
}
