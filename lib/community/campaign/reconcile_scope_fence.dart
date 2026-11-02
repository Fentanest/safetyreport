// M1d 제품용 ScopeFence (Q-I2): `CampaignSender._saveFenced`/`_checkpointFenced`와
// 같은 술어의 공개 구현. **같은 tx executor로** 읽는다(바깥 Database를 부르면 교착).
//
// 확인하는 것: ① live context가 active이고 고정 snapshot과 모든 필드가 같음
// (owner·dataset·local·generation·connection·grant·writer_epoch·contributor)
// ② `upload` lease가 `campaign:<token>`이고 만료 전 ③ 고정 로그인 epoch 불변.
// run 행의 lease/상태/세대는 [reconcileTxFence]가 따로 본다.
library;

import 'package:sqflite/sqflite.dart';

import '../community_store.dart' show isoUtc;
import '../v3/run_identity.dart' show UploadRunSnapshot;
import 'run_key.dart';

/// [liveOwner]/[liveLoginEpoch]는 DB 밖(auth) 값이라 fence 호출 시점에 읽는다.
Future<bool> Function(DatabaseExecutor tx) campaignProductScopeFence({
  required CampaignRunKey key,
  required UploadRunSnapshot snapshot,
  required String leaseToken,
  required Future<String?> Function() liveOwner,
  String? expectedLoginEpoch,
  Future<String?> Function()? liveLoginEpoch,
  DateTime Function()? clock,
}) {
  final now = clock ?? DateTime.now;
  return (tx) async {
    if (expectedLoginEpoch != null &&
        liveLoginEpoch != null &&
        await liveLoginEpoch() != expectedLoginEpoch) {
      return false;
    }
    final owner = await liveOwner();
    if (owner == null || owner != snapshot.owner) return false;
    if (key.accountId != snapshot.owner) return false;
    if (key.generation != snapshot.campaignGeneration) return false;
    final ctxRows = await tx.query('context', where: 'id=1');
    if (ctxRows.isEmpty || ctxRows.single['state'] != 'active') return false;
    final ctx = ctxRows.single;
    final localRows = await tx.query('meta',
        columns: ['value'], where: 'key=?', whereArgs: ['local_dataset_id']);
    final local = localRows.isEmpty ? '' : '${localRows.single['value']}';
    if (local != snapshot.localDatasetId) return false;
    if (ctx['dataset_key'] != snapshot.datasetKey) return false;
    if (ctx['connection_id'] != snapshot.connectionId) return false;
    if (ctx['consent_grant_id'] != snapshot.consentGrantId) return false;
    if (ctx['writer_epoch'] != snapshot.writerEpoch) return false;
    if (ctx['contributor_fingerprint'] != snapshot.contributorFingerprint) {
      return false;
    }
    final lease = await tx.query('leases',
        columns: ['owner', 'until'], where: 'name=?', whereArgs: ['upload']);
    if (lease.isEmpty) return false;
    if (lease.single['owner'] != 'campaign:$leaseToken') return false;
    if ((lease.single['until'] as String?)?.compareTo(isoUtc(now().toUtc())) !=
        1) {
      return false;
    }
    return true;
  };
}
