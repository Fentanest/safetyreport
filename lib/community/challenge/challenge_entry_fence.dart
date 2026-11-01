// M1b item5: challenge 진입 fence (account/grant/epoch).
// live activeContext와 ACK challenge의 account/dataset/connection 대조 +
// live grant/epoch 존재·일치 확인. 통과하지 못하면 enqueue하지 않는다.
// [expectedGrantId]/[expectedEpoch]는 ACK 수신 시점에 본 grant/epoch이며,
// 주면 live 값과 동일해야 한다(grant/epoch 교체 검출, P2-A).
library;

import 'challenge_models.dart';

/// challenge enqueue 진입 허용 여부 (pure, 시험 가능).
/// - liveContext가 없거나 liveOwner가 없으면 거부.
/// - challenge의 account/dataset/connection이 live와 다르면 거부.
/// - live에 grant/epoch이 없으면 거부(준비 안 됨).
/// - expected를 주면 live grant/epoch와 동일해야 한다(교체 검출).
bool challengeEnqueueAllowed({
  required IssuedChallenge challenge,
  required Map<String, Object?>? liveContext,
  required String? liveOwner,
  Object? expectedGrantId,
  Object? expectedEpoch,
}) {
  if (liveContext == null || liveOwner == null) return false;
  if (challenge.accountId != liveOwner) return false;
  if (challenge.datasetKey != liveContext['dataset_key']) return false;
  if (challenge.connectionId != liveContext['connection_id']) return false;
  final grant = liveContext['consent_grant_id'];
  final epoch = liveContext['writer_epoch'];
  if (grant == null || (grant is String && grant.isEmpty)) return false;
  if (epoch == null) return false;
  if (expectedGrantId != null && expectedGrantId != grant) return false;
  if (expectedEpoch != null && expectedEpoch != epoch) return false;
  return true;
}
