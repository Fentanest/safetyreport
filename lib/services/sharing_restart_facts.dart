// D274 "공유 새로 시작": 판정에 쓰는 Dart 쪽 사실을 원천에서 만든다(설계 v4.5 §1.3, I0-5 B′).
//
// 해석기는 하나다: auth authority는 `AuthCommitFence.authorityFromRows`, 삭제 대기는 [deletionPendingFromMeta],
// 개인 계정 변경은 D1 독립 확인과 같은 규칙(`control_recovery_source.dart:402-410`). 다음 시작의 재판정은 fence 안이라
// community.db를 열 수 없으므로 community 행은 evidence v3 `communityRows`(native 임시 사본에서 읽은 원시 행)에서,
// 개인 쪽 사실은 개인 DB·파일 목록 판독(`inspectControlBootstrapSources`의 개인 항목, community fence와 무관)에서 읽는다.
// 읽지 못한 사실은 `unreadable`이다(없음이 아니다). 원시 행은 진단·로그에 남기지 않는다.
import '../community/auth/auth_commit_fence.dart';
import '../community/sharing_restart_state.dart';
import 'sharing_restart_judge.dart';
import 'transfer_intake.dart';

/// meta `deletion_pending:*` 행 → 삭제 대기 있음/없음/형식 위반. 값이 빈 문자열이거나 문자열이 아니면 형식 위반
/// (기존 접두어 판독 `legacy_adoption_intake.dart:304-315`와 같은 규칙).
TransferRead deletionPendingFromMeta(List<Map<String, Object?>> rows) {
  for (final r in rows) {
    final key = r['key'], value = r['value'];
    if (key is! String ||
        !key.startsWith('deletion_pending:') ||
        value is! String ||
        value.isEmpty) {
      return TransferRead.unreadable;
    }
  }
  return rows.isEmpty ? TransferRead.absent : TransferRead.present;
}

/// 원 auth pending이 공식 계정 변경인가(`phase=transitioning`, `transition_kind=officialScope`, auth_transition.dart:676).
TransferRead officialScopePendingFrom(AuthAuthoritySnapshot? authority) =>
    authority != null &&
        authority.phase == AuthPhase.transitioning &&
        authority.transitionKind == AuthTransitionKind.officialScope.name
    ? TransferRead.present
    : TransferRead.absent;

/// community 행 묶음 → (authority dbUuid, 공식 계정 변경 pending, 삭제 대기).
({
  RestartFactValue authorityDbUuid,
  TransferRead officialScopePending,
  TransferRead deletionPending,
})
communityFactsFromRows(TransferCommunityRows rows) {
  switch (rows.state) {
    case TransferRead.absent:
      return (
        authorityDbUuid: const RestartFactValue.absent(),
        officialScopePending: TransferRead.absent,
        deletionPending: TransferRead.absent,
      );
    case TransferRead.unreadable:
      return (
        authorityDbUuid: const RestartFactValue.unreadable(),
        officialScopePending: TransferRead.unreadable,
        deletionPending: TransferRead.unreadable,
      );
    case TransferRead.present:
  }
  RestartFactValue authority;
  TransferRead official;
  try {
    final snapshot = AuthCommitFence.authorityFromRows(
      tablePresent: rows.authorityTable!,
      rows: rows.authority!,
    );
    authority = snapshot == null
        ? const RestartFactValue.absent()
        : RestartFactValue.present(snapshot.dbUuid);
    official = officialScopePendingFrom(snapshot);
  } on AuthFenceWait {
    authority = const RestartFactValue.unreadable();
    official = TransferRead.unreadable;
  }
  return (
    authorityDbUuid: authority,
    officialScopePending: official,
    deletionPending: deletionPendingFromMeta(rows.deletionPending!),
  );
}

/// evidence의 `db_incarnation` → 사실 값. `noSharedDb`와 행 없음은 모두 absent(파일 유무는 따로 본다).
RestartFactValue dbIncarnationFrom(TransferIncarnation inc) =>
    switch (inc.state) {
      TransferRead.present => RestartFactValue.present(inc.value!),
      TransferRead.absent => const RestartFactValue.absent(),
      TransferRead.unreadable => const RestartFactValue.unreadable(),
    };

/// F6가 재시작을 막는가(설계 §1.3). 재시작 자신의 격리(같은 id)는 막지 않는다 — 부르는 쪽이 먼저 이어 간다.
SharingRestartRefusal? transferBlockFrom(TransferDecision decision) =>
    switch (decision) {
      TransferUnresolved() => SharingRestartRefusal.transferUnresolved,
      TransferResume() ||
      TransferredIn() => SharingRestartRefusal.transferInProgress,
      NotTransferred() => null,
    };

/// F6 can prove that a device was not transferred despite an unreadable
/// independent input. V4 also requires a complete read before moving files.
bool sharedHistoryTransferReadFailed(TransferEvidence evidence) =>
    evidence.ledger == TransferLedger.unreadable ||
    evidence.sharedFiles.containsValue(TransferRead.unreadable) ||
    [
      evidence.nativeControlFamily,
      evidence.ownerCreationRecord,
      evidence.attestationSequence,
      evidence.nativeWorkState,
      evidence.cRowMismatch,
      evidence.personalAccountChange,
      evidence.sharedPrefsKeys,
      evidence.creationReceipt.state,
      evidence.sharedDbIncarnation.state,
      evidence.communityRows.state,
    ].contains(TransferRead.unreadable);

/// 다음 시작의 재판정 사실(fence 안). community 행은 evidence, 개인 쪽은 개인 판독.
SharingRestartFacts restartFactsAtStart({
  required bool android,
  required TransferEvidence evidence,
  required TransferDecision decision,
  required TransferRead personalChange,
  required String communityFileKey,
}) {
  final community = communityFactsFromRows(evidence.communityRows);
  return SharingRestartFacts(
    android: android,
    transferBlock: transferBlockFrom(decision),
    personalChange: personalChange,
    communityFile:
        evidence.sharedFiles[communityFileKey] ?? TransferRead.unreadable,
    dbIncarnation: dbIncarnationFrom(evidence.sharedDbIncarnation),
    authorityDbUuid: community.authorityDbUuid,
    deletionPending: community.deletionPending,
    officialScopePending: community.officialScopePending,
    unlink: RestartUnlinkCheck.notChecked,
  );
}
