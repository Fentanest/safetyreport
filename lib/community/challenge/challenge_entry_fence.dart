// M1b item5: challenge 진입 fence (account/grant/epoch).
// live activeContext와 ACK challenge의 account/dataset/connection 대조 +
// live grant/epoch 존재·일치 확인. 통과하지 못하면 enqueue하지 않는다.
// [expectedGrantId]/[expectedEpoch]는 요청을 보내기 전에 고정한 upload
// snapshot에서 가져온 grant/epoch이며, 주면 live 값과 동일해야 한다.
// 응답 대기 중 grant/epoch이 교체돼도 이전 요청의 ACK를 걸러낼 수 있다.
// 수신한 뒤 새 live 값을 expected로 채우면 비교가 항상 맞아 이전 요청의
// ACK를 걸러내지 못하므로 금지한다 (M1e 배선 주의).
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

/// M1e join fence (design v1 §B.3): every expected value comes from the
/// **request body that was fixed before sending**, never from the live context
/// (a live-derived expected value always matches and cannot detect a swap).
/// Returns null when the challenge may be queued, otherwise the first failing
/// field: `owner|account|dataset|connection|grant|epoch`. All inputs are
/// required; a missing body field fails closed.
String? challengeFenceFailure({
  required IssuedChallenge challenge,
  required Map<String, Object?> requestBody,
  required Map<String, Object?>? liveContext,
  required String? runOwner,
}) {
  if (runOwner == null || liveContext == null) return 'owner';
  if (challenge.accountId != runOwner ||
      challenge.accountId != requestBody['account_id']) {
    return 'account';
  }
  final dataset = requestBody['dataset_key'];
  if (dataset is! String ||
      challenge.datasetKey != dataset ||
      dataset != liveContext['dataset_key']) {
    return 'dataset';
  }
  final connection = requestBody['connection_id'];
  if (connection is! String ||
      challenge.connectionId != connection ||
      connection != liveContext['connection_id']) {
    return 'connection';
  }
  final grant = requestBody['consent_grant_id'];
  if (grant == null ||
      (grant is String && grant.isEmpty) ||
      grant != liveContext['consent_grant_id']) {
    return 'grant';
  }
  final epoch = requestBody['writer_epoch'];
  if (epoch == null || epoch != liveContext['writer_epoch']) return 'epoch';
  return null;
}
