// D274 "공유 새로 시작": native·OWNER 쪽 port의 Dart 면(설계 v4.5 §5.2 I0-2·I0-4). 재판정에 필요한 community
// 행은 별도 채널이 아니라 evidence v2 `communityRows`로 온다(B′).
//
// 채널은 `com.fentanest.app_file_storage/files`. 메서드 이름·인자 키·응답 키는 I0에 고정한 글자 그대로다.
// 응답은 엄격히 판독한다: 키가 어긋나거나 모르는 값이면 "알 수 없음"으로 다루고, 다른 값으로 바꾸지 않는다.
// O2가 OWNER `TransferChannel.argumentKeys`에 같은 표를 넣으면 [SharingRestartChannelNames.argumentKeys]와
// 같아야 한다(시험이 두 표를 비교한다 — 통합 때).
import 'dart:convert';

import 'package:app_file_storage/app_file_storage.dart'
    show DatabaseStorage, TransferChannel;
import 'package:flutter/services.dart';

import '../community/sharing_restart_state.dart';
import 'sharing_restart_request.dart';

abstract final class SharingRestartChannelNames {
  static const eligibility = 'transferRestartEligibility';
  static const claim = 'transferRestartClaim';
  static const begin = 'transferRestartBegin';
  static const sweepTemporaryCopies = 'transferSweepTemporaryCopies';

  static const Map<String, Set<String>> argumentKeys = {
    eligibility: {},
    claim: {},
    begin: {'id', 'communityKey', 'sharedFiles'},
    sweepTemporaryCopies: {},
  };

  /// typed 오류 code(I0-4·I0-7).
  static const claimRefused = 'RESTART_CLAIM_REFUSED';
}

/// 남은 복구 계획의 journal 단계 가운데 진행 중인 것(`RecoveryJournalPhase` wire,
/// community_attestation `ControlRecoveryModels.kt:92`). `approved`는 진행 중이 아니다.
const restartPlanPhases = {
  'planned',
  'archived',
  'candidate',
  'awaiting_source',
  'awaiting_pending',
  'approving',
};

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// native 판정 port 응답(I0-4 `transferRestartEligibility`).
sealed class NativeRestartEligibility {
  const NativeRestartEligibility();

  /// 엄격한 판독. 위반은 [NativeEligibilityUnreadable]`(portReplyMalformed)`.
  static NativeRestartEligibility fromWire(Object? wire) {
    if (wire is! Map) return const NativeEligibilityUnreadable(_malformed);
    final keys = wire.keys.toSet();
    const expected = {'verdict', 'reason', 'planPhase', 'planBound'};
    if (keys.length != expected.length || !keys.containsAll(expected)) {
      return const NativeEligibilityUnreadable(_malformed);
    }
    final verdict = wire['verdict'];
    final reason = wire['reason'];
    final phase = wire['planPhase'];
    final bound = wire['planBound'];
    switch (verdict) {
      case 'not_eligible':
        final r = SharingRestartRefusal.fromWire(reason);
        if (r == null || !_nativeNotEligible.contains(r)) break;
        if (r == SharingRestartRefusal.recoveryInProgress) {
          if (phase is! String || !restartPlanPhases.contains(phase)) break;
          if (bound != null && (bound is! String || !_uuid.hasMatch(bound))) {
            break;
          }
          return NativeEligibilityRecoveryInProgress(phase, bound as String?);
        }
        if (phase != null || bound != null) break;
        return NativeEligibilityNotEligible(r);
      case 'unreadable':
        final r = SharingRestartRefusal.fromWire(reason);
        if (r == null || !_nativeUnreadable.contains(r)) break;
        if (phase != null || bound != null) break;
        return NativeEligibilityUnreadable(r);
      default:
        final v = SharingRestartVerdict.fromWire(verdict);
        // native는 원천 이유 판정을 혼자 내지 않는다(설계 §1.2).
        if (v == null ||
            v == SharingRestartVerdict.sourceMismatchDuringRecovery ||
            reason != null ||
            phase != null ||
            bound != null) {
          break;
        }
        return NativeEligibilityTarget(v);
    }
    return const NativeEligibilityUnreadable(_malformed);
  }

  static const _malformed = SharingRestartRefusal.portReplyMalformed;
  static const _nativeNotEligible = {
    SharingRestartRefusal.healthy,
    SharingRestartRefusal.recoveryInProgress,
    SharingRestartRefusal.archiveOrCandidateMismatch,
    SharingRestartRefusal.quarantineUnfinished,
    SharingRestartRefusal.unsupportedSchema,
    SharingRestartRefusal.legacyAdoptionInProgress,
    // R1 빈칸 결정(D274-R1-BLANKS-DECISION-fable.md A·D, D320): 계획이 없는 상태들 — planPhase·planBound 없음.
    SharingRestartRefusal.recoveryPending,
    SharingRestartRefusal.archiveOrphan,
    SharingRestartRefusal.controlFamilyLost,
  };
  static const _nativeUnreadable = {
    SharingRestartRefusal.journalUnreadable,
    SharingRestartRefusal.probeIoFailed,
    SharingRestartRefusal.probeChangedWhileReading,
    SharingRestartRefusal.probeUnexpected,
    SharingRestartRefusal.lineageUnclassified,
    SharingRestartRefusal.portMissing,
    SharingRestartRefusal.portThrew,
    SharingRestartRefusal.quarantineManifestInvalid,
  };
}

/// native가 원천에서 증명한 대상(원천 이유 판정 밖의 넷).
final class NativeEligibilityTarget extends NativeRestartEligibility {
  const NativeEligibilityTarget(this.verdict);
  final SharingRestartVerdict verdict;
}

/// 남은 복구 계획이 진행 중이다. Dart가 다시 계산한 사실과 합쳐 원천 이유 판정을 할 수 있다.
final class NativeEligibilityRecoveryInProgress
    extends NativeRestartEligibility {
  const NativeEligibilityRecoveryInProgress(this.planPhase, this.planBound);
  final String planPhase;

  /// 계획 journal의 `continuity.bound`. 없으면 null.
  final String? planBound;
}

final class NativeEligibilityNotEligible extends NativeRestartEligibility {
  const NativeEligibilityNotEligible(this.reason);
  final SharingRestartRefusal reason;
}

final class NativeEligibilityUnreadable extends NativeRestartEligibility {
  const NativeEligibilityUnreadable(this.reason);
  final SharingRestartRefusal reason;
}

enum SharedHistoryEvidenceKind {
  noPlan('no_plan'),
  plannedNone('planned_none'),
  unboundFresh('unbound_fresh');

  const SharedHistoryEvidenceKind(this.wire);
  final String wire;
}

sealed class NativeSharedHistoryRead {
  const NativeSharedHistoryRead();

  static NativeSharedHistoryRead fromWire(Object? value) {
    if (value is! Map) return const SharedHistoryUnknown();
    final original = NativeRestartEligibility.fromWire(value['original']);
    final status = value['status'];
    if (status == 'not_applicable' &&
        value.length == 2 &&
        original is! NativeEligibilityUnreadable) {
      return SharedHistoryNotApplicable(original);
    }
    if (status == 'outstanding' &&
        value.length == 2 &&
        original is NativeEligibilityNotEligible &&
        const {
          SharingRestartRefusal.controlFamilyLost,
          SharingRestartRefusal.legacyAdoptionInProgress,
          SharingRestartRefusal.healthy,
        }.contains(original.reason)) {
      return const SharedHistoryOutstanding();
    }
    if (status == 'unbound_fresh') {
      if (value.length != 7 ||
          !value.containsKey('snapshotPath') ||
          !value.containsKey('captureRetryPath') ||
          original is! NativeEligibilityNotEligible ||
          original.reason != SharingRestartRefusal.healthy ||
          value['kind'] != SharedHistoryEvidenceKind.unboundFresh.wire) {
        return const SharedHistoryUnknown();
      }
      final ref = value['sourceRef'];
      final id = value['captureId'];
      final path = value['snapshotPath'];
      final retry = value['captureRetryPath'];
      if (!SharingRestartRecord.validSourceRef(ref) ||
          id is! String ||
          !_uuid.hasMatch(id) ||
          path is! String ||
          !allowedCopy(path, id, 'community.db') ||
          !allowedCopy(retry, id, 'community_capture_retry.json')) {
        return const SharedHistoryUnknown();
      }
      return SharedHistoryCapture(
        kind: SharedHistoryEvidenceKind.unboundFresh,
        sourceRef: ref as String,
        captureId: id,
        snapshotPath: path,
        captureRetryPath: retry as String?,
      );
    }
    if (status != 'absent_family' ||
        value.length != 7 ||
        !value.containsKey('snapshotPath') ||
        !value.containsKey('captureRetryPath') ||
        original is! NativeEligibilityNotEligible ||
        !const {
          SharingRestartRefusal.controlFamilyLost,
          SharingRestartRefusal.legacyAdoptionInProgress,
        }.contains(original.reason)) {
      return const SharedHistoryUnknown();
    }
    final kind = switch (value['kind']) {
      'no_plan' => SharedHistoryEvidenceKind.noPlan,
      'planned_none' => SharedHistoryEvidenceKind.plannedNone,
      _ => null,
    };
    final ref = value['sourceRef'];
    final id = value['captureId'];
    final path = value['snapshotPath'];
    final retry = value['captureRetryPath'];
    if (kind == null ||
        !SharingRestartRecord.validSourceRef(ref) ||
        id is! String ||
        !_uuid.hasMatch(id) ||
        !allowedCopy(path, id, 'community.db') ||
        !allowedCopy(retry, id, 'community_capture_retry.json')) {
      return const SharedHistoryUnknown();
    }
    if ((kind == SharedHistoryEvidenceKind.noPlan) !=
        (original.reason == SharingRestartRefusal.controlFamilyLost)) {
      return const SharedHistoryUnknown();
    }
    return SharedHistoryCapture(
      kind: kind,
      sourceRef: ref as String,
      captureId: id,
      snapshotPath: path as String?,
      captureRetryPath: retry as String?,
    );
  }

  static bool allowedCopy(Object? path, String id, String name) =>
      path == null ||
      path is String &&
          path.startsWith('/') &&
          path.endsWith('/sharing-restart-reads/$id/$name');
}

final class SharedHistoryNotApplicable extends NativeSharedHistoryRead {
  const SharedHistoryNotApplicable(this.original);
  final NativeRestartEligibility original;
}

final class SharedHistoryUnknown extends NativeSharedHistoryRead {
  const SharedHistoryUnknown();
}

final class SharedHistoryOutstanding extends NativeSharedHistoryRead {
  const SharedHistoryOutstanding();
}

final class SharedHistoryCapture extends NativeSharedHistoryRead {
  const SharedHistoryCapture({
    required this.kind,
    required this.sourceRef,
    required this.captureId,
    required this.snapshotPath,
    this.captureRetryPath,
  });
  final SharedHistoryEvidenceKind kind;
  final String sourceRef;
  final String captureId;
  final String? snapshotPath;
  final String? captureRetryPath;
}

enum SharedHistoryBegin { started, sourceChanged, outstanding }

enum SharedHistoryManifestState { moving, keysRecorded, complete }

/// The extra calls are confined to the setup screen and the v2 startup route.
class SharedHistoryRestartChannel {
  SharedHistoryRestartChannel({MethodChannel? channel})
    : _channel = channel ?? DatabaseStorage.channel;
  final MethodChannel _channel;

  Future<Object?> _call(
    String method, [
    Map<String, Object?> args = const {},
  ]) => _channel.invokeMethod<Object?>(
    method,
    TransferChannel.arguments(method, args),
  );

  Future<T> withCapture<T>(
    Future<T> Function(NativeSharedHistoryRead) read,
  ) async {
    final evidence = NativeSharedHistoryRead.fromWire(
      await _call(TransferChannel.restartInspectHistory),
    );
    try {
      return await read(evidence);
    } finally {
      if (evidence is SharedHistoryCapture) {
        await _call(TransferChannel.restartReleaseHistory, {
          'captureId': evidence.captureId,
        });
      }
    }
  }

  Future<bool> confirm(
    SharedHistoryCapture capture,
    SharingRestartRecord request,
  ) async => switch (await _call(TransferChannel.restartConfirmHistory, {
    'captureId': capture.captureId,
    'request': jsonEncode(request.toWire()),
  })) {
    true => true,
    false => false,
    _ => throw const FormatException('restart_history_confirmation'),
  };

  Future<SharedHistoryBegin> begin(
    String id,
    SharedHistoryCapture capture,
  ) async => switch (await _call(TransferChannel.restartBeginHistory, {
    'id': id,
    'captureId': capture.captureId,
  })) {
    'started' => SharedHistoryBegin.started,
    'source_changed' => SharedHistoryBegin.sourceChanged,
    'outstanding' => SharedHistoryBegin.outstanding,
    _ => throw const FormatException('restart_history_begin'),
  };

  Future<SharedHistoryManifestState> resume(String id) async =>
      switch (await _call(TransferChannel.restartResumeHistory, {'id': id})) {
        'moving' => SharedHistoryManifestState.moving,
        'keysRecorded' => SharedHistoryManifestState.keysRecorded,
        'complete' => SharedHistoryManifestState.complete,
        _ => throw const FormatException('restart_history_manifest'),
      };

  Future<void> update(SharingRestartRecord request) async => _call(
    TransferChannel.restartUpdateHistory,
    {'request': jsonEncode(request.toWire())},
  );
}

/// claim이 거절됐다(이 프로세스가 이미 제어를 썼다). 결함 신호다.
final class RestartClaimRefused implements Exception {
  const RestartClaimRefused(this.reason);
  final String reason;
  @override
  String toString() => 'RestartClaimRefused($reason)';
}

/// 재시작 단계가 부르는 native·OWNER 면. 시험은 가짜를 끼운다.
abstract interface class SharingRestartNative {
  /// 판정 port. 채널 오류는 [NativeEligibilityUnreadable]`(portThrew)`로 돌려준다(삼키지 않고 값으로).
  Future<NativeRestartEligibility> eligibility();

  /// 차가운 소유자 확인. 거절은 [RestartClaimRefused], 그 밖의 실패는 그대로 던진다.
  Future<void> claim();

  /// userRestart 격리 manifest를 만든다(이동 전). 실패는 그대로 던진다.
  Future<void> begin({
    required String id,
    required String communityKey,
    required List<String> sharedFiles,
  });

  /// 죽은 프로세스가 남긴 native 임시 사본(`transfer-incarnation-*`)을 지운다(v4.5 검토 ④). 실패는 그대로 던진다.
  Future<void> sweepTemporaryCopies();
}

final class ChannelSharingRestartNative implements SharingRestartNative {
  ChannelSharingRestartNative({MethodChannel? channel})
    : _channel =
          channel ??
          const MethodChannel('com.fentanest.app_file_storage/files');
  final MethodChannel _channel;

  Future<Object?> _call(String method, [Map<String, Object?> args = const {}]) {
    final keys = SharingRestartChannelNames.argumentKeys[method]!;
    if (args.length != keys.length || !keys.containsAll(args.keys)) {
      throw ArgumentError.value(args.keys, method, 'expected $keys');
    }
    return _channel.invokeMethod<Object?>(method, args);
  }

  @override
  Future<NativeRestartEligibility> eligibility() async {
    try {
      return NativeRestartEligibility.fromWire(
        await _call(SharingRestartChannelNames.eligibility),
      );
    } catch (_) {
      return const NativeEligibilityUnreadable(SharingRestartRefusal.portThrew);
    }
  }

  @override
  Future<void> claim() async {
    try {
      await _call(SharingRestartChannelNames.claim);
    } on PlatformException catch (e) {
      if (e.code == SharingRestartChannelNames.claimRefused) {
        throw RestartClaimRefused('${e.details}');
      }
      rethrow;
    }
  }

  @override
  Future<void> begin({
    required String id,
    required String communityKey,
    required List<String> sharedFiles,
  }) async {
    await _call(SharingRestartChannelNames.begin, {
      'id': id,
      'communityKey': communityKey,
      'sharedFiles': sharedFiles,
    });
  }

  @override
  Future<void> sweepTemporaryCopies() async {
    await _call(SharingRestartChannelNames.sweepTemporaryCopies);
  }
}
