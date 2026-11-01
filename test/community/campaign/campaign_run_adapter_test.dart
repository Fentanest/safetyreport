// M1b item4+5: campaign adapter (W4 single source) + entry fence.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:safetyreport/community/campaign/campaign_run_adapter.dart';
import 'package:safetyreport/community/campaign/run_key.dart';
import 'package:safetyreport/community/community_store.dart';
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
  group('campaignEntryAllowed (account/grant/epoch fence)', () {
    test('live 일치 시 허용', () {
      expect(
        campaignEntryAllowed(
          key: testKey(),
          owner: 'owner-1',
          liveContext: liveCtx(),
          liveLocal: 'local-1',
        ),
        isTrue,
      );
    });
    test('live 없음·owner 불일치·dataset/local 불일치 시 거부', () {
      expect(
        campaignEntryAllowed(
          key: testKey(),
          owner: 'owner-1',
          liveContext: null,
          liveLocal: 'local-1',
        ),
        isFalse,
      );
      expect(
        campaignEntryAllowed(
          key: testKey(),
          owner: 'owner-2',
          liveContext: liveCtx(),
          liveLocal: 'local-1',
        ),
        isFalse,
      );
      expect(
        campaignEntryAllowed(
          key: testKey(dataset: 'b'),
          owner: 'owner-1',
          liveContext: liveCtx(),
          liveLocal: 'local-1',
        ),
        isFalse,
      );
      expect(
        campaignEntryAllowed(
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
        campaignEntryAllowed(
            key: testKey(),
            owner: 'owner-1',
            liveContext: noGrant,
            liveLocal: 'local-1'),
        isFalse,
      );
      final noEpoch = liveCtx()..remove('writer_epoch');
      expect(
        campaignEntryAllowed(
            key: testKey(),
            owner: 'owner-1',
            liveContext: noEpoch,
            liveLocal: 'local-1'),
        isFalse,
      );
      final noConn = liveCtx()..remove('connection_id');
      expect(
        campaignEntryAllowed(
            key: testKey(),
            owner: 'owner-1',
            liveContext: noConn,
            liveLocal: 'local-1'),
        isFalse,
      );
    });
  });

  group('W4CampaignRunIdAdapter (W4 single source)', () {
    late Directory dir;
    late CommunityStore store;

    setUp(() async {
      sqfliteFfiInit();
      dir = await Directory.systemTemp.createTemp('campaign-adapter-');
      store = await CommunityStore.open(
          path: '${dir.path}/community.db', factory: databaseFactoryFfi);
      await store.setContext(liveCtx());
      await store.setMeta('local_dataset_id', 'local-1');
    });

    tearDown(() async {
      final path = store.path;
      await store.db.close();
      await CommunityStore.closeForTest(path);
      await dir.delete(recursive: true);
    });

    test('fence 통과 시 W4 run_id를 그대로 돌려준다 (단일 원천)', () async {
      final adapter = W4CampaignRunIdAdapter(store: store, owner: 'owner-1');
      final key = testKey();
      final viaAdapter = await adapter.resolveRunId(key);
      expect(viaAdapter, isNotNull);
      final direct = await resolveUploadRunId(
        store: store,
        context: {...liveCtx(), 'campaign_generation': 1},
        owner: 'owner-1',
      );
      expect(viaAdapter, direct);
      // 재호출해도 같은 id (W4 영속).
      expect(await adapter.resolveRunId(key), direct);
    });

    test('fence 실패 시 null (slice 미발급)', () async {
      final adapter = W4CampaignRunIdAdapter(store: store, owner: 'owner-1');
      // dataset 불일치.
      expect(await adapter.resolveRunId(testKey(dataset: 'b')), isNull);
      // owner 불일치.
      final other =
          W4CampaignRunIdAdapter(store: store, owner: 'owner-2');
      expect(await other.resolveRunId(testKey()), isNull);
    });
  });
}
