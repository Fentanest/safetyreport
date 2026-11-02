// M1d 제품 ScopeFence (Q-I2): 모든 필드 변경과 lease 상실이 fence를 닫는다 + 통합.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/reconcile_model.dart';
import 'package:safetyreport/community/campaign/reconcile_rec_store.dart';
import 'package:safetyreport/community/campaign/reconcile_scope_fence.dart';
import 'package:safetyreport/community/campaign/reconcile_sender.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/v3/run_identity.dart' show UploadRunSnapshot;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'reconcile_test_support.dart';

const _local = 'local-1';
final _snap = UploadRunSnapshot(
  runId: runId,
  owner: accountId,
  datasetKey: 'd' * 64,
  localDatasetId: _local,
  campaignGeneration: 1,
  connectionId: 'conn',
  consentGrantId: 'grant',
  writerEpoch: 3,
  contributorFingerprint: 'fp',
);

void main() {
  late Harness h;
  late CommunityStore cs;
  var owner0 = accountId;
  var epoch0 = 'e1';

  Future<void> setCtx({
    String state = 'active',
    String conn = 'conn',
    String grant = 'grant',
    int epoch = 3,
    String dataset = 'dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd',
    String fp = 'fp',
  }) async {
    await h.db.insert(
        'context',
        {
          'id': 1,
          'state': state,
          'connection_id': conn,
          'consent_grant_id': grant,
          'writer_epoch': epoch,
          'dataset_key': dataset,
          'contributor_fingerprint': fp,
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> setLease({String token = owner, Duration ttl = const Duration(hours: 1)}) =>
      h.db.insert('leases',
          {'name': 'upload', 'owner': 'campaign:$token', 'until': isoUtc(DateTime.now().add(ttl))},
          conflictAlgorithm: ConflictAlgorithm.replace);

  Future<bool> fence() => h.db.transaction((tx) => campaignProductScopeFence(
        key: keyOf(),
        snapshot: _snap,
        leaseToken: owner,
        liveOwner: () async => owner0,
        expectedLoginEpoch: 'e1',
        liveLoginEpoch: () async => epoch0,
      )(tx));

  setUp(() async {
    sqfliteFfiInit();
    owner0 = accountId;
    epoch0 = 'e1';
    final dir = await newTempDir();
    cs = await CommunityStore.open(path: '${dir.path}/c.db', factory: databaseFactoryFfi);
    h = Harness.fromDb(dir, cs.db);
    await h.initTables();
    await cs.setMeta('local_dataset_id', _local);
    await setCtx();
    await setLease();
  });
  tearDown(() => h.dispose());

  test('모든 조건이 맞으면 통과', () async => expect(await fence(), isTrue));

  test('필드 하나씩 바뀌면 닫힌다', () async {
    await setCtx(grant: 'g2');
    expect(await fence(), isFalse);
    await setCtx(epoch: 4);
    expect(await fence(), isFalse);
    await setCtx(conn: 'c2');
    expect(await fence(), isFalse);
    await setCtx(fp: 'other');
    expect(await fence(), isFalse);
    await setCtx(dataset: 'e' * 64);
    expect(await fence(), isFalse);
    await setCtx(state: 'inactive');
    expect(await fence(), isFalse);
    await setCtx();
    expect(await fence(), isTrue);
    await cs.setMeta('local_dataset_id', 'rotated');
    expect(await fence(), isFalse);
  });

  test('owner·로그인 epoch·lease(소유자/만료/없음)가 바뀌면 닫힌다', () async {
    owner0 = 'someone-else';
    expect(await fence(), isFalse);
    owner0 = accountId;
    epoch0 = 'e2';
    expect(await fence(), isFalse);
    epoch0 = 'e1';
    await setLease(token: 'other');
    expect(await fence(), isFalse);
    await setLease(ttl: const Duration(seconds: -5));
    expect(await fence(), isFalse);
    await h.db.delete('leases');
    expect(await fence(), isFalse);
  });

  test('통합: 응답 도착 전에 grant가 회전하면 정착 0 (StepLostScope)', () async {
    final fix = await h.start(items: [item(1), item(2)]);
    final s = CampaignReconcileSender(
      store: h.store,
      transport: h.transport,
      sign: (b) async => fakeDer(b),
      sequenceAllocator: () async => ++h.seq,
      scopeFence: campaignProductScopeFence(
        key: keyOf(),
        snapshot: _snap,
        leaseToken: owner,
        liveOwner: () async => owner0,
      ),
      scopeCurrent: () async => true,
      clock: () => h.clock,
    );
    h.transport.handler = (b) async {
      await setCtx(grant: 'rotated');
      return h.accountComplete(fix, device: h.deviceComplete(fix, [item(1), item(2)]));
    };
    final r = await s.step(
        key: keyOf(), expectedAttemptSeq: 1, leaseToken: owner, runId: runId,
        sessionScope: sessionScope, uploadPause: false);
    expect(r, isA<StepLostScope>());
    expect(await RecStore(h.db).get(keyOf().stableId, 1, 'scope:account'), isNull);
    expect((await h.store.loadRun(keyOf()))!.state, isNot('complete'));
    // grant 복구 → 같은 요청이 재전송되어 정착
    await setCtx();
    h.transport.handler = (b) async =>
        h.accountComplete(fix, device: h.deviceComplete(fix, [item(1), item(2)]));
    final r2 = await s.step(
        key: keyOf(), expectedAttemptSeq: 1, leaseToken: owner, runId: runId,
        sessionScope: sessionScope, uploadPause: false);
    expect((r2 as StepSettled).terminal, isTrue);
  });
}
