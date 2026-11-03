// M1b item4+5: W4 snapshot·run ID adapter — campaign이 run_id를 W4 resolver 한 곳에서 받는다.
// W1 추상 타입(CampaignRunKey -> String?)의 실제 구현. fake를 이 구현으로 잇는다.
//
// Fence 계약 (P2-A): expected snapshot 대조. pre-resolve로 key가 live scope를
// 가리키는지 검사하고, resolve 뒤에는 반환된 snapshot 전체(ID+scope)를 key 및
// 재조회 live와 대조한다. grant/epoch 교체·회전 사이를 비동기로 통과하면 옛
// 실행을 거부(null)하고 다음 실행이 새 scope로 회복한다. 전송·저장 시점도 같은
// [scopeSnapshotMatchesLive] predicate를 쓴다(사용법은 run_identity.dart 참조).
library;

import '../../services/community_auth_service.dart';
import '../auth/authorized_sql.dart' as auth;
import '../auth/product_auth_fence.dart' show authorizedV3State;
import '../v3/persistence.dart' show v3StateScope;
import '../challenge/challenge_errors.dart' show rethrowSqlAuthorityFailure;
import '../community_store.dart';
import '../v3/run_identity.dart' as v3;
import 'run_key.dart';

/// Pre-resolve gate: key가 live scope를 가리키는지. grant/epoch 존재까지만
/// 보고, 동일성 대조는 resolve 뒤 snapshot으로 한다.
bool campaignKeyMatchesLive({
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

/// Post-resolve gate: 반환된 snapshot이 key와 현재 live를 함께 가리키는지.
/// expected snapshot의 connection/grant/epoch/fingerprint가 live와 하나라도
/// 다르면 거부한다. [expectedLoginEpoch]를 주면 로그인 세대까지 대조한다.
bool campaignSnapshotAllowed({
  required CampaignRunKey key,
  required v3.UploadRunSnapshot snapshot,
  required String owner,
  required String? liveOwner,
  required Map<String, Object?>? liveContext,
  required String liveLocal,
  String? expectedLoginEpoch,
  String? liveLoginEpoch,
}) {
  if (liveOwner == null || liveOwner != owner || key.accountId != owner) {
    return false;
  }
  if (snapshot.owner != owner) return false;
  if (expectedLoginEpoch != null && expectedLoginEpoch != liveLoginEpoch) {
    return false;
  }
  // live activeContext에는 campaign_generation이 없으므로(컨텍스트 필드 아님),
  // key 세대로 보정한 scope와 대조한다. 회전·grant/epoch 교체는 다른 필드에서
  // 그대로 검출된다.
  final liveScope = {
    ...?liveContext,
    'campaign_generation': key.generation,
  };
  if (!v3.scopeSnapshotMatchesLive(
    expected: snapshot,
    liveOwner: liveOwner,
    liveContext: liveScope,
    liveLocal: liveLocal,
  )) {
    return false;
  }
  return snapshot.datasetKey == key.datasetKey &&
      snapshot.localDatasetId == key.localDatasetId &&
      snapshot.campaignGeneration == key.generation;
}

/// W4-backed resolver: W1 추상 타입을 [v3.tryResolveUploadRunSnapshot]으로 잇는다.
/// 저장 실패·fence 불통과는 null을 돌려준다(미준비→ slice 미발급, P2-C).
/// run_id 값 자체는 W4 lane이 소유·영속한다. campaign 패키지는 저장하지 않는다(B2).
class W4CampaignRunIdAdapter implements CampaignRunIdResolver {
  W4CampaignRunIdAdapter({
    required this.store,
    required this.owner,
    this.writeRunner,
    this.sessionOwner,
    this.sessionLoginEpoch,
  });

  final CommunityStore store;
  final String owner;
  final auth.UnitSqlRunner? writeRunner;

  /// 현재 인증 세션 owner 조회. null이면 CommunityAuthService에서 읽어
  /// 생성 당시 문자열을 재확인한다(P2-A). 시험에서는 가짜를 주입한다.
  final Future<String?> Function()? sessionOwner;

  /// 현재 로그인 세대 조회. 주면 snapshot 대조에 로그인 세대까지 포함한다.
  /// 시험에서는 가짜를 주입한다.
  final Future<String?> Function()? sessionLoginEpoch;

  Future<String?> _liveOwner() => sessionOwner?.call() ??
      CommunityAuthService.instance.sessionUserId();

  Future<String?> _liveLoginEpoch() => sessionLoginEpoch?.call() ?? (() async {
        final id = await CommunityAuthService.instance.workLogIdentity();
        return id?.loginEpoch;
      })();

  @override
  Future<String?> resolveRunId(CampaignRunKey key) async =>
      (await resolveSnapshot(key))?.runId;

  /// Snapshot 반환형 진입점 (M1c). ID와 그 ID를 확정한 snapshot을 함께
  /// 보존해 전송 직전에 검증한다. String run ID만 받아 새 live scope를
  /// 기대값으로 재구성하지 않는다.
  Future<v3.UploadRunSnapshot?> resolveSnapshot(CampaignRunKey key) async {    // live를 한 번 읽어 pre-resolve fence에 쓴다. 같은 값을 resolver에도
    // 넘겨 local을 두 번 읽는 race(P2-A)를 없앤다.
    final live = await store.activeContext();
    final local = await store.localDatasetId();
    final liveOwner = await _liveOwner();
    final loginEpoch = await _liveLoginEpoch();
    if (liveOwner != owner) return null;
    if (!campaignKeyMatchesLive(
        key: key, owner: owner, liveContext: live, liveLocal: local)) {
      return null;
    }
    final merged = {...live!, 'campaign_generation': key.generation};
    // P2-C: 저장 실패는 null로 전파된다(비영속 UUID 성공 처리 금지).
    v3.UploadRunSnapshot? snapshot;
    final write = writeRunner;
    if (write == null) {
      if (auth.UnitAuthSession.current != null) {
        auth.AuthSqlInvocation.deny(const auth.AuthStale('run_identity_writer_required'));
      }
      snapshot = await v3.tryResolveUploadRunSnapshot(
        store: store, context: merged, owner: owner, localOverride: local);
    } else {
      try {
        snapshot = await write((tx, wc) async {
          final session = auth.UnitAuthSession.current;
          if (session == null) {
            auth.AuthSqlInvocation.deny(const auth.AuthStale('unit_execution_required'));
          }
          final state = await authorizedV3State(
            tx: tx, writeContext: wc, ticket: session.ticket,
            scope: v3StateScope(owner: owner, dataset: key.datasetKey, local: local));
          return v3.resolveUploadRunSnapshot(
            store: store, context: merged, owner: owner,
            executor: tx, sqlState: state, localOverride: local);
        });
      } catch (error, stack) {
        rethrowSqlAuthorityFailure(error, stack);
        // Storage failure is normalized only after writer rollback and Close.
        return null;
      }
    }
    if (snapshot == null) return null;
    // 비동기 경계 뒤 재검증: 회전·grant/epoch 교체면 옛 실행을 거부한다.
    final live2 = await store.activeContext();
    final local2 = await store.localDatasetId();
    final liveOwner2 = await _liveOwner();
    final loginEpoch2 = await _liveLoginEpoch();
    if (loginEpoch != loginEpoch2) return null;
    if (!campaignSnapshotAllowed(
      key: key,
      snapshot: snapshot,
      owner: owner,
      liveOwner: liveOwner2,
      liveContext: live2,
      liveLocal: local2,
      expectedLoginEpoch: loginEpoch,
      liveLoginEpoch: loginEpoch2,
    )) {
      return null;
    }
    return snapshot;
  }
}
