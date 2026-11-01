// M1b item4: W4 snapshot·run ID adapter — campaign이 run_id를 W4 resolver 한 곳에서 받는다.
// W1 추상 타입(CampaignRunKey -> String?)의 실제 구현. fake를 이 구현으로 잇는다.
library;

import '../community_store.dart';
import '../v3/run_identity.dart' as v3;
import 'run_key.dart';

/// campaign 진입 fence (M1b item5): live scope와 key·owner·grant/epoch 대조.
/// - liveContext가 없으면 거부한다.
/// - key의 account/dataset/local이 live와 다르면 거부한다.
/// - live에 connection/grant/epoch이 없으면 거부한다(준비 안 됨).
bool campaignEntryAllowed({
  required CampaignRunKey key,
  required String owner,
  required Map<String, Object?>? liveContext,
  required String liveLocal,
}) {
  if (liveContext == null) return false;
  if (key.accountId != owner) return false;
  if (key.datasetKey != liveContext['dataset_key']) return false;
  if (key.localDatasetId != liveLocal) return false;
  final connection = liveContext['connection_id'];
  final grant = liveContext['consent_grant_id'];
  final epoch = liveContext['writer_epoch'];
  if (connection == null || (connection is String && connection.isEmpty)) {
    return false;
  }
  if (grant == null || (grant is String && grant.isEmpty)) return false;
  if (epoch == null) return false;
  return true;
}

/// W4-backed resolver: W1 추상 타입을 [resolveUploadRunId]로 잇는다.
/// fence를 통과하지 못하면 null을 돌려준다(미준비 → slice 미발급, P3-2).
/// run_id 값 자체는 W4 lane이 소유·영속한다. campaign 패키지는 저장하지 않는다(B2).
class W4CampaignRunIdAdapter implements CampaignRunIdResolver {
  W4CampaignRunIdAdapter({required this.store, required this.owner});

  final CommunityStore store;
  final String owner;

  @override
  Future<String?> resolveRunId(CampaignRunKey key) async {
    final live = await store.activeContext();
    final local = await store.localDatasetId();
    if (!campaignEntryAllowed(
        key: key, owner: owner, liveContext: live, liveLocal: local)) {
      return null;
    }
    final merged = {...live!, 'campaign_generation': key.generation};
    try {
      return await v3.resolveUploadRunId(
          store: store, context: merged, owner: owner);
    } catch (_) {
      return null;
    }
  }
}
