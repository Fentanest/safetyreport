// D274 "공유 새로 시작": 제안 판정과 다음 시작의 재판정(설계 v4.4 §1.2·§1.3·§2.3, F-4).
//
// 순수 함수다. 입력은 native 판정 port 응답과 같은 시점에 읽은 Dart 쪽 사실이고, 판독·입출력은 부르는 쪽이 한다.
// 원칙: 원천에서 증명된 상태만 대상이다. 읽지 못한 사실은 "알 수 없음"이지 "없음"이 아니다(제안·적용 0).
// 원천 이유 판정(`source_mismatch_during_recovery`)은 이유 문자열이 아니라 다시 계산한 사실 넷으로만 한다.
import '../community/sharing_restart_state.dart';
import 'sharing_restart_native.dart';
import 'transfer_intake.dart' show TransferRead;

/// 값이 있는 사실 하나(`present`일 때만 [value]).
final class RestartFactValue {
  const RestartFactValue.absent() : state = TransferRead.absent, value = null;
  const RestartFactValue.unreadable()
    : state = TransferRead.unreadable,
      value = null;
  const RestartFactValue.present(String this.value)
    : state = TransferRead.present;
  final TransferRead state;
  final String? value;
}

/// 카카오 연결 끊김 확인(D298). 다음 시작의 재판정은 네트워크를 쓰지 않으므로 [notChecked].
enum RestartUnlinkCheck { linked, unlinked, unknown, notChecked }

/// 한 번의 판정에 쓰는 Dart 쪽 사실. 모두 같은 시점에 읽는다.
final class SharingRestartFacts {
  const SharingRestartFacts({
    required this.android,
    required this.transferBlock,
    required this.personalChange,
    required this.communityFile,
    required this.dbIncarnation,
    required this.authorityDbUuid,
    required this.deletionPending,
    required this.officialScopePending,
    required this.unlink,
  });

  final bool android;

  /// F6가 막고 있으면 [SharingRestartRefusal.transferUnresolved]·[SharingRestartRefusal.transferInProgress].
  final SharingRestartRefusal? transferBlock;

  /// 개인 계정 변경 행(T4)·`.exchange*` 흔적.
  final TransferRead personalChange;

  /// community DB 파일(`databases/community.db`).
  final TransferRead communityFile;

  /// community meta `db_incarnation`.
  final RestartFactValue dbIncarnation;

  /// auth authority 행의 `dbUuid`. 행이 없으면 absent.
  final RestartFactValue authorityDbUuid;

  /// community meta `deletion_pending:*`.
  final TransferRead deletionPending;

  /// 원 auth pending이 공식 계정 변경.
  final TransferRead officialScopePending;
  final RestartUnlinkCheck unlink;
}

/// 원천 이유 판정은 계획이 독립 기록 확인 단계에 멈췄을 때만 본다.
const _sourceCheckPhase = 'awaiting_source';

/// V4 needs a successful account, transfer, and shared-store read. A stable
/// previous shared account or previously activated database (including a
/// pre-incarnation store with no auth_authority row) is permitted.
SharingRestartRefusal? sharedHistoryRestartBlock(SharingRestartFacts facts) {
  if (!facts.android) return SharingRestartRefusal.notAndroid;
  if (facts.transferBlock case final block?) return block;
  if (facts.personalChange != TransferRead.absent) {
    return SharingRestartRefusal.personalAccountChange;
  }
  if (facts.officialScopePending != TransferRead.absent) {
    return SharingRestartRefusal.officialScopePending;
  }
  if (facts.deletionPending == TransferRead.present) {
    return SharingRestartRefusal.deletionPending;
  }
  if (facts.deletionPending == TransferRead.unreadable ||
      facts.communityFile == TransferRead.unreadable ||
      facts.dbIncarnation.state == TransferRead.unreadable ||
      facts.authorityDbUuid.state == TransferRead.unreadable ||
      (facts.communityFile == TransferRead.present &&
          facts.dbIncarnation.state == TransferRead.absent &&
          facts.authorityDbUuid.state != TransferRead.absent) ||
      (facts.authorityDbUuid.value != null &&
          facts.authorityDbUuid.value != facts.dbIncarnation.value)) {
    return SharingRestartRefusal.sharedStoreUnreadable;
  }
  if (facts.unlink == RestartUnlinkCheck.unlinked) {
    return SharingRestartRefusal.kakaoUnlinked;
  }
  return null;
}

/// 멈춘 공유 화면에서 제안할지(설계 §1.2·§1.3).
SharingRestartOffer judgeRestartOffer(
  NativeRestartEligibility native,
  SharingRestartFacts facts,
) {
  if (!facts.android) {
    return const RestartNotOffered(SharingRestartRefusal.notAndroid);
  }
  final SharingRestartVerdict verdict;
  SharingRestartSourceReason? sourceReason;
  switch (native) {
    case NativeEligibilityUnreadable(:final reason):
      return RestartOfferUnknown(reason);
    case NativeEligibilityNotEligible(:final reason):
      return RestartNotOffered(reason);
    case NativeEligibilityTarget(verdict: final v):
      verdict = v;
    case NativeEligibilityRecoveryInProgress(
      :final planPhase,
      :final planBound,
    ):
      if (planPhase != _sourceCheckPhase) {
        return const RestartNotOffered(
          SharingRestartRefusal.recoveryInProgress,
        );
      }
      final fact = _sourceFact(facts, planBound);
      switch (fact) {
        case _SourceUnknown():
          return const RestartOfferUnknown(
            SharingRestartRefusal.sharedStoreUnreadable,
          );
        case _SourceNone():
          return const RestartNotOffered(
            SharingRestartRefusal.recoveryInProgress,
          );
        case _SourceFound(:final reason):
          verdict = SharingRestartVerdict.sourceMismatchDuringRecovery;
          sourceReason = reason;
      }
  }
  if (facts.transferBlock case final block?) return RestartNotOffered(block);
  switch (facts.personalChange) {
    case TransferRead.present:
      return const RestartNotOffered(
        SharingRestartRefusal.personalAccountChange,
      );
    case TransferRead.unreadable:
      return const RestartOfferUnknown(
        SharingRestartRefusal.personalAccountChange,
      );
    case TransferRead.absent:
  }
  switch (facts.officialScopePending) {
    case TransferRead.present:
      return const RestartNotOffered(
        SharingRestartRefusal.officialScopePending,
      );
    case TransferRead.unreadable:
      return const RestartOfferUnknown(
        SharingRestartRefusal.officialScopePending,
      );
    case TransferRead.absent:
  }
  switch (facts.deletionPending) {
    case TransferRead.present:
      return const RestartNeedsDeletionFirst();
    case TransferRead.unreadable:
      return const RestartOfferUnknown(
        SharingRestartRefusal.sharedStoreUnreadable,
      );
    case TransferRead.absent:
  }
  if (facts.unlink == RestartUnlinkCheck.unlinked) {
    return const RestartNeedsUnlinkHandling();
  }
  return RestartOffered(verdict, sourceReason: sourceReason);
}

sealed class _SourceFact {
  const _SourceFact();
}

final class _SourceUnknown extends _SourceFact {
  const _SourceUnknown();
}

final class _SourceNone extends _SourceFact {
  const _SourceNone();
}

final class _SourceFound extends _SourceFact {
  const _SourceFound(this.reason);
  final SharingRestartSourceReason reason;
}

/// 다시 계산한 사실 넷(F-4). 순서는 고정이다: 파일 → `db_incarnation` → authority → 계획 bound.
_SourceFact _sourceFact(SharingRestartFacts f, String? planBound) {
  switch (f.communityFile) {
    case TransferRead.unreadable:
      return const _SourceUnknown();
    case TransferRead.absent:
      return const _SourceFound(
        SharingRestartSourceReason.sourceCommunityAbsent,
      );
    case TransferRead.present:
  }
  final String d;
  switch (f.dbIncarnation) {
    case RestartFactValue(state: TransferRead.unreadable):
      return const _SourceUnknown();
    case RestartFactValue(state: TransferRead.absent):
      return const _SourceFound(SharingRestartSourceReason.sourceUuidAbsent);
    case RestartFactValue(:final value):
      d = value!;
  }
  switch (f.authorityDbUuid) {
    case RestartFactValue(state: TransferRead.unreadable):
      return const _SourceUnknown();
    case RestartFactValue(state: TransferRead.present, :final value)
        when value != d:
      return const _SourceFound(
        SharingRestartSourceReason.authScopeInconsistent,
      );
    default:
  }
  if (planBound != null && planBound != d) {
    return const _SourceFound(
      SharingRestartSourceReason.boundIncarnationMismatch,
    );
  }
  return const _SourceNone();
}

/// 다음 시작의 재판정 결과.
sealed class SharingRestartApply {
  const SharingRestartApply();
}

final class RestartApply extends SharingRestartApply {
  const RestartApply();
}

/// 이제 정상이다 — 멈춤 문구를 보이지 않는다(§2.4 보탬 ②).
final class RestartNowHealthy extends SharingRestartApply {
  const RestartNowHealthy();
}

final class RestartNotApplied extends SharingRestartApply {
  const RestartNotApplied(this.reason);
  final SharingRestartRefusal reason;
}

/// 확인 기록(`requested`)을 다음 시작에서 다시 판정한다. 대상이면 적용, 아니면 적용하지 않는다.
/// 원천 이유 판정은 제안 때와 같은 이유일 때만 적용한다(덧붙인 안전장치, 증명은 사실 자체다).
SharingRestartApply judgeRestartApply({
  required SharingRestartVerdict requestedVerdict,
  required SharingRestartSourceReason? requestedSourceReason,
  required NativeRestartEligibility native,
  required SharingRestartFacts facts,
}) {
  final offer = judgeRestartOffer(native, facts);
  switch (offer) {
    case RestartOffered(:final verdict, :final sourceReason):
      const source = SharingRestartVerdict.sourceMismatchDuringRecovery;
      if ((requestedVerdict == source || verdict == source) &&
          (requestedVerdict != verdict ||
              requestedSourceReason != sourceReason)) {
        return const RestartNotApplied(
          SharingRestartRefusal.sourceReasonChanged,
        );
      }
      return const RestartApply();
    case RestartNotOffered(reason: SharingRestartRefusal.healthy):
      return const RestartNowHealthy();
    case RestartNotOffered(:final reason):
      return RestartNotApplied(reason);
    case RestartOfferUnknown(:final reason):
      return RestartNotApplied(reason);
    case RestartNeedsDeletionFirst():
      return const RestartNotApplied(SharingRestartRefusal.deletionPending);
    case RestartNeedsUnlinkHandling():
      return const RestartNotApplied(SharingRestartRefusal.kakaoUnlinked);
  }
}
