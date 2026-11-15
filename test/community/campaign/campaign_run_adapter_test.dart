// M1b item4+5 (R2 P2-A/P2-C): campaign adapter (W4 single source) + fence.
// - pre-resolve key/live 대조, post-resolve snapshot 대조 (expected snapshot 비교)
// - 저장 실패 → null (비영속 UUID 성공 처리 금지)
// - 회전·grant/epoch 교체 시 옛 실행 거부 + 새 scope 회복
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/campaign/campaign_run_adapter.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/persistence.dart';
import 'package:safetyreport/community/v3/run_identity.dart';

CampaignRunKey testKey({
  String account = 'owner-1',
  String dataset = 'a',
  String local = 'local-1',
  int generation = 1,
}) =>
    CampaignRunKey(
      accountId: account,
      datasetKey: dataset * 64,
      localDatasetId: local,
      generation: generation,
    );

Map<String, Object?> liveCtx({String dataset = 'a'}) => {
      'contributor_fingerprint': 'fp1',
      'connection_id': 'c1',
      'writer_epoch': 7,
      'dataset_key': dataset * 64,
      'consent_grant_id': 'g1',
      'policy_version': 'p1',
      'consent_text_sha256': 's1',
      'source_app': 'safetyreport-mobile',
      'source_mode': 'standalone',
    };

void main() {
  group('campaignKeyMatchesLive (pre-resolve)', () {
    test('live 일치 시 허용', () {
      expect(
        campaignKeyMatchesLive(
          key: testKey(),
          owner: 'owner-1',
          liveContext: liveCtx(),
          liveLocal: 'local-1',
        ),
        isTrue,
      );
    });
    test('live 없음·owner·dataset·local 불일치 시 거부', () {
      expect(
        campaignKeyMatchesLive(
          key: testKey(),
          owner: 'owner-1',
          liveContext: null,
          liveLocal: 'local-1',
        ),
        isFalse,
      );
      expect(
        campaignKeyMatchesLive(
          key: testKey(),
          owner: 'owner-2',
          liveContext: liveCtx(),
          liveLocal: 'local-1',
        ),
        isFalse,
      );
      expect(
        campaignKeyMatchesLive(
          key: testKey(dataset: 'b'),
          owner: 'owner-1',
          liveContext: liveCtx(),
          liveLocal: 'local-1',
        ),
        isFalse,
      );
      expect(
        campaignKeyMatchesLive(
          key: testKey(local: 'local-2'),
          owner: 'owner-1',
          liveContext: liveCtx(),
          liveLocal: 'local-1',
        ),
        isFalse,
      );
    });
    test('grant/connection/epoch 없으면 거부', () {
      final noGrant = liveCtx()..remove('consent_grant_id');
      expect(
        campaignKeyMatchesLive(
            key: testKey(),
            owner: 'owner-1',
            liveContext: noGrant,
            liveLocal: 'local-1'),
        isFalse,
      );
      final noEpoch = liveCtx()..remove('writer_epoch');
      expect(
        campaignKeyMatchesLive(
            key: testKey(),
            owner: 'owner-1',
            liveContext: noEpoch,
            liveLocal: 'local-1'),
        isFalse,
      );
    });
  });

  group('campaignSnapshotAllowed (post-resolve, expected 비교)', () {
    UploadRunSnapshot snap({
      String owner = 'owner-1',
      String dataset = 'a',
      String local = 'local-1',
      Object? gen = 1,
      Object? conn = 'c1',
      Object? grant = 'g1',
      Object? epoch = 7,
    }) =>
        UploadRunSnapshot(
          runId: 'run-1',
          owner: owner,
          datasetKey: dataset * 64,
          localDatasetId: local,
          campaignGeneration: gen,
          connectionId: conn,
          consentGrantId: grant,
          writerEpoch: epoch,
          contributorFingerprint: 'fp1',
        );

    test('grant/epoch 교체 snapshot은 live와 다르면 거부', () {
      // g1/7로 핀된 snapshot이 g2/8 live와 만나면 거부.
      expect(
        campaignSnapshotAllowed(
          key: testKey(),
          snapshot: snap(),
          owner: 'owner-1',
          liveOwner: 'owner-1',
          liveContext: {...liveCtx(), 'consent_grant_id': 'g2', 'writer_epoch': 8},
          liveLocal: 'local-1',
        ),
        isFalse,
      );
      // connection 교체도 거부.
      expect(
        campaignSnapshotAllowed(
          key: testKey(),
          snapshot: snap(),
          owner: 'owner-1',
          liveOwner: 'owner-1',
          liveContext: {...liveCtx(), 'connection_id': 'c2'},
          liveLocal: 'local-1',
        ),
        isFalse,
      );
    });

    test('owner·로그인 세대 불일치는 거부', () {
      expect(
        campaignSnapshotAllowed(
          key: testKey(),
          snapshot: snap(),
          owner: 'owner-1',
          liveOwner: 'owner-2',
          liveContext: liveCtx(),
          liveLocal: 'local-1',
        ),
        isFalse,
      );
      expect(
        campaignSnapshotAllowed(
          key: testKey(),
          snapshot: snap(),
          owner: 'owner-1',
          liveOwner: 'owner-1',
          liveContext: liveCtx(),
          liveLocal: 'local-1',
          expectedLoginEpoch: 'e1',
          liveLoginEpoch: 'e2',
        ),
        isFalse,
      );
    });

    test('일치 시 허용', () {
      expect(
        campaignSnapshotAllowed(
          key: testKey(),
          snapshot: snap(),
          owner: 'owner-1',
          liveOwner: 'owner-1',
          liveContext: liveCtx(),
          liveLocal: 'local-1',
          expectedLoginEpoch: 'e1',
          liveLoginEpoch: 'e1',
        ),
        isTrue,
      );
    });
  });

  group('W4CampaignRunIdAdapter (W4 single source)', () {
    late Directory dir;
    late CommunityStore store;

    setUp(() async {
      sqfliteFfiInit();
      dir = await Directory.systemTemp.createTemp('campaign-adapter-');
      store = await CommunityStore.open(scopeRoot: '${'${dir.path}/community.db'}.scope', 
          path: '${dir.path}/community.db', factory: databaseFactoryFfi);
      await store.setContext(liveCtx());
      await store.setMeta('local_dataset_id', 'local-1');
    });

    tearDown(() async {
      final path = store.path;
      await CommunityStore.closeForTest(path);
      await dir.delete(recursive: true);
    });

    W4CampaignRunIdAdapter adapter() => W4CampaignRunIdAdapter(
          store: store,
          owner: 'owner-1',
          sessionOwner: () async => 'owner-1',
          sessionLoginEpoch: () async => 'e1',
        );

    test('fence 통과 시 W4 run_id를 그대로 돌려준다 (단일 원천)', () async {
      final key = testKey();
      final viaAdapter = await adapter().resolveRunId(key);
      expect(viaAdapter, isNotNull);
      final direct = await resolveUploadRunId(
        store: store,
        context: {...liveCtx(), 'campaign_generation': 1},
        owner: 'owner-1',
      );
      expect(viaAdapter, direct);
      // 재호출해도 같은 id (W4 영속).
      expect(await adapter().resolveRunId(key), direct);
    });

    test('fence 실패·owner 불일치 시 null (slice 미발급)', () async {
      expect(await adapter().resolveRunId(testKey(dataset: 'b')), isNull);
      final other = W4CampaignRunIdAdapter(
        store: store,
        owner: 'owner-2',
        sessionOwner: () async => 'owner-1',
        sessionLoginEpoch: () async => 'e1',
      );
      expect(await other.resolveRunId(testKey()), isNull);
    });

    test('회전 뒤 옛 key는 거부하고 L2 scope에 행을 남기지 않는다', () async {
      // L1 key로 먼저 resolve (L1 scope 행 생김).
      final before = await adapter().resolveRunId(testKey());
      expect(before, isNotNull);
      // local 회전 + 새 context.
      await store.rotateDataset('restore');
      final local2 = await store.localDatasetId();
      expect(local2, isNot('local-1'));
      await store.setContext(liveCtx());
      // 옛 L1 key는 거부된다 (pre-resolve local 불일치).
      expect(await adapter().resolveRunId(testKey()), isNull);
      // L2 scope에는 run_identity 행이 없다 (잘못된 scope에 저장 금지).
      final scope2 =
          v3StateScope(owner: 'owner-1', dataset: 'a' * 64, local: local2);
      final rows = await store.db.query(
        'v3_client_state',
        where: 'scope=? AND key LIKE ?',
        whereArgs: [scope2, 'run_identity%'],
      );
      expect(rows, isEmpty);
      // 새 scope key로는 회복된다.
      final recovered = await adapter().resolveRunId(testKey(local: local2));
      expect(recovered, isNotNull);
      expect(recovered, isNot(before));
    });

    test('저장 실패 시 null을 돌려준다 (P2-C, 비영속 UUID 금지)', () async {
      final scope = v3StateScope(
          owner: 'owner-1', dataset: 'a' * 64, local: 'local-1');
      await SqlV3State(store.db, scope).initialize();
      await store.db.execute(
        "CREATE TRIGGER block_run_identity BEFORE INSERT ON v3_client_state "
        "WHEN NEW.key LIKE 'run_identity%' "
        "BEGIN SELECT RAISE(ABORT, 'blocked'); END;",
      );
      addTearDown(() async {
        try {
          await store.db.execute('DROP TRIGGER block_run_identity');
        } catch (_) {}
      });
      expect(await adapter().resolveRunId(testKey()), isNull);
      final rows = await store.db.query(
        'v3_client_state',
        where: 'key LIKE ?',
        whereArgs: ['run_identity%'],
      );
      expect(rows, isEmpty);
    });
  });
}
