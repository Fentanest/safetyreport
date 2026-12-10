// D274 "공유 새로 시작" 사용자 확인 기록(설계 v4.3 §2.1, I0-1).
//
// 경로: `<noBackupFilesDir>/sharing-restart/request.json`. creation-scope 밖이다(그 폴더는 재시작이 옮긴다).
// 쓰기는 OWNER 개인 파일 모듈(원자 교체). 키는 정확히 9개이고, 하나라도 어긋나면 형식 위반이다
// (R2 수리 1회차: `failedStarts` 추가 — 시작 단계가 연속으로 끝나지 못한 횟수).
// 읽지 못한 기록은 "없음"이 아니다(typed 실패) — 앱은 이 기록을 지우거나 덮어 "없음"으로 만들지 않는다
// (총괄 결정 5). native(R1)는 이 파일을 직접 읽지 않는다 — OWNER 질의 `TransferQuarantine.restartRequestPending`
// (`RestartRequest.kt`, 계약 E9-5·E9-6)으로만 안다: `requested`이거나 이 판독기와 같은 규칙으로 형식 위반·읽기
// 실패면 pending이고, 그때 제어 열기를 비고착으로 미룬다. 두 판독은 공용 fixture
// `packages/app_file_storage/test/fixtures/sharing_restart_request_v1.json`로 묶여 있다.
import 'dart:convert';
import 'dart:io';

import 'package:app_file_storage/app_file_storage.dart'
    show DatabaseStorage, PrivateFiles, TransferChannel;
import 'package:path/path.dart' as p;

import '../community/creation_scope_record.dart';
import '../community/sharing_restart_state.dart';

export '../community/sharing_restart_state.dart' show UnboundLegacySourceReason;

const unboundLegacyEligibility = 'unbound_legacy_store_blocked';

enum SharingRestartRequestState {
  requested('requested'),
  applied('applied'),
  notApplied('not_applied');

  const SharingRestartRequestState(this.wire);
  final String wire;
}

/// `outcome`의 닫힌 값: `applied`, `now_healthy`, 또는 [SharingRestartRefusal]의 wire.
abstract final class SharingRestartOutcome {
  static const applied = 'applied';
  static const nowHealthy = 'now_healthy';
}

enum SharedHistoryRestartRefusal {
  sourceChanged('shared_history_source_changed'),
  outstanding('shared_upload_outstanding');

  const SharedHistoryRestartRefusal(this.wire);
  final String wire;
}

final class SharingRestartRecord {
  const SharingRestartRecord({
    required this.restartId,
    required this.state,
    required SharingRestartVerdict this.eligibility,
    required this.sourceReason,
    required this.requestedAtSec,
    required this.quarantineId,
    required this.outcome,
    this.failedStarts = 0,
  }) : sourceRef = null,
       unboundSourceReason = null;

  const SharingRestartRecord._sharedHistory({
    required this.restartId,
    required this.state,
    required String this.sourceRef,
    this.unboundSourceReason,
    required this.requestedAtSec,
    required this.quarantineId,
    required this.outcome,
    required this.failedStarts,
  }) : eligibility = null,
       sourceReason = null;

  static const formatVersion = 1;
  static const sharedHistoryFormatVersion = 2;
  static const sharedHistoryEligibility = 'shared_control_history_blocked';
  static const unboundLegacyEligibility = 'unbound_legacy_store_blocked';
  static final _digest = RegExp(r'^[0-9a-f]{64}$');
  static bool validSourceRef(Object? value) =>
      value is String && value.length == 64 && _digest.hasMatch(value);
  static final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );

  final String restartId;
  final SharingRestartRequestState state;
  final SharingRestartVerdict? eligibility;
  final String? sourceRef;
  bool get isSharedHistory => sourceRef != null;

  /// formatVersion 2 `unbound_legacy_store_blocked`일 때만 있다.
  final UnboundLegacySourceReason? unboundSourceReason;
  bool get isUnboundLegacy => unboundSourceReason != null;

  /// [eligibility]가 [SharingRestartVerdict.sourceMismatchDuringRecovery]일 때만 있다.
  final SharingRestartSourceReason? sourceReason;
  final int requestedAtSec;

  /// `applied`일 때 [restartId]와 같다. 그 밖에는 null.
  final String? quarantineId;

  /// `requested`일 때 null. `applied`일 때 `applied`. `not_applied`일 때 `now_healthy` 또는 거절 이유 wire.
  final String? outcome;

  /// 이 확인 기록으로 시작 단계가 연속으로 끝나지 못한 횟수(claim 거절·그 밖 실패). 0 이상. 확인할 때 0.
  /// 2 이상이면 "다시 열어 주세요"는 이미 틀린 약속이라 화면은 D273 둘째 문구로 바꾼다.
  final int failedStarts;

  /// 시작 단계가 또 끝나지 못했다(상태는 `requested` 그대로, 다음 시작이 다시 한다).
  SharingRestartRecord failedStart() =>
      _transition(state, quarantineId, outcome, failedStarts + 1);

  /// 사용자가 확인한 직후의 기록.
  factory SharingRestartRecord.requested({
    required String restartId,
    required SharingRestartVerdict eligibility,
    SharingRestartSourceReason? sourceReason,
    required int requestedAtSec,
  }) => SharingRestartRecord(
    restartId: restartId,
    state: SharingRestartRequestState.requested,
    eligibility: eligibility,
    sourceReason: sourceReason,
    requestedAtSec: requestedAtSec,
    quarantineId: null,
    outcome: null,
  ).._validate();

  factory SharingRestartRecord.requestedSharedHistory({
    required String restartId,
    required String sourceRef,
    required int requestedAtSec,
  }) => SharingRestartRecord._sharedHistory(
    restartId: restartId,
    state: SharingRestartRequestState.requested,
    sourceRef: sourceRef,
    requestedAtSec: requestedAtSec,
    quarantineId: null,
    outcome: null,
    failedStarts: 0,
  ).._validate();

  factory SharingRestartRecord.requestedUnboundLegacy({
    required String restartId,
    required String sourceRef,
    required UnboundLegacySourceReason sourceReason,
    required int requestedAtSec,
  }) => SharingRestartRecord._sharedHistory(
    restartId: restartId,
    state: SharingRestartRequestState.requested,
    sourceRef: sourceRef,
    unboundSourceReason: sourceReason,
    requestedAtSec: requestedAtSec,
    quarantineId: null,
    outcome: null,
    failedStarts: 0,
  ).._validate();

  SharingRestartRecord applied() => _transition(
    SharingRestartRequestState.applied,
    restartId,
    SharingRestartOutcome.applied,
    failedStarts,
  );

  /// 재판정에서 적용하지 않았다. [outcome]은 `now_healthy` 또는 [SharingRestartRefusal] wire.
  SharingRestartRecord notApplied(String outcome) => _transition(
    SharingRestartRequestState.notApplied,
    null,
    outcome,
    failedStarts,
  );

  SharingRestartRecord _transition(
    SharingRestartRequestState next,
    String? quarantine,
    String? result,
    int attempts,
  ) =>
      (isSharedHistory
            ? SharingRestartRecord._sharedHistory(
                restartId: restartId,
                state: next,
                sourceRef: sourceRef!,
                unboundSourceReason: unboundSourceReason,
                requestedAtSec: requestedAtSec,
                quarantineId: quarantine,
                outcome: result,
                failedStarts: attempts,
              )
            : SharingRestartRecord(
                restartId: restartId,
                state: next,
                eligibility: eligibility!,
                sourceReason: sourceReason,
                requestedAtSec: requestedAtSec,
                quarantineId: quarantine,
                outcome: result,
                failedStarts: attempts,
              ))
        .._validate();

  Map<String, Object?> toWire() => {
    'formatVersion': isSharedHistory
        ? sharedHistoryFormatVersion
        : formatVersion,
    'restartId': restartId,
    'state': state.wire,
    'eligibility': isUnboundLegacy
        ? unboundLegacyEligibility
        : eligibility?.wire ?? sharedHistoryEligibility,
    if (isSharedHistory) 'sourceRef': sourceRef,
    if (isUnboundLegacy)
      'sourceReason': unboundSourceReason!.wire
    else if (!isSharedHistory)
      'sourceReason': sourceReason?.wire,
    'requestedAtSec': requestedAtSec,
    'quarantineId': quarantineId,
    'outcome': outcome,
    'failedStarts': failedStarts,
  };

  static const _keys = {
    'formatVersion',
    'restartId',
    'state',
    'eligibility',
    'sourceReason',
    'requestedAtSec',
    'quarantineId',
    'outcome',
    'failedStarts',
  };

  /// 엄격한 판독. 어떤 위반이든 [FormatException].
  static SharingRestartRecord fromWire(Object? wire) {
    if (wire is! Map) throw const FormatException('not an object');
    final version = wire['formatVersion'];
    if (version is! int ||
        (version != formatVersion && version != sharedHistoryFormatVersion)) {
      throw const FormatException('formatVersion');
    }
    final sharedHistory = version == sharedHistoryFormatVersion;
    final rawEligibility = wire['eligibility'];
    final unboundLegacy =
        sharedHistory && rawEligibility == unboundLegacyEligibility;
    final expected = switch ((sharedHistory, unboundLegacy)) {
      (true, true) => {..._keys, 'sourceRef'},
      (true, false) => {
        ..._keys.where((key) => key != 'sourceReason'),
        'sourceRef',
      },
      (false, _) => _keys,
    };
    final keys = wire.keys.toSet();
    if (keys.length != expected.length || !keys.containsAll(expected)) {
      throw const FormatException('key set');
    }
    final id = wire['restartId'];
    final at = wire['requestedAtSec'];
    final q = wire['quarantineId'];
    final o = wire['outcome'];
    final failed = wire['failedStarts'];
    final state = SharingRestartRequestState.values
        .where((s) => s.wire == wire['state'])
        .firstOrNull;
    if (id is! String ||
        at is! int ||
        state == null ||
        (q != null && q is! String) ||
        (o != null && o is! String) ||
        failed is! int) {
      throw const FormatException('value');
    }
    if (sharedHistory) {
      final ref = wire['sourceRef'];
      if (!validSourceRef(ref)) {
        throw const FormatException('sourceRef');
      }
      if (unboundLegacy) {
        final unboundReason = UnboundLegacySourceReason.fromWire(
          wire['sourceReason'],
        );
        if (unboundReason == null) {
          throw const FormatException('sourceReason');
        }
        return SharingRestartRecord._sharedHistory(
          restartId: id,
          state: state,
          sourceRef: ref as String,
          unboundSourceReason: unboundReason,
          requestedAtSec: at,
          quarantineId: q as String?,
          outcome: o as String?,
          failedStarts: failed,
        ).._validate();
      }
      if (rawEligibility != sharedHistoryEligibility) {
        throw const FormatException('eligibility');
      }
      return SharingRestartRecord._sharedHistory(
        restartId: id,
        state: state,
        sourceRef: ref as String,
        requestedAtSec: at,
        quarantineId: q as String?,
        outcome: o as String?,
        failedStarts: failed,
      ).._validate();
    }
    final verdict = SharingRestartVerdict.fromWire(rawEligibility);
    final rawReason = wire['sourceReason'];
    final reason = rawReason == null
        ? null
        : SharingRestartSourceReason.fromWire(rawReason);
    if (verdict == null || (rawReason != null && reason == null)) {
      throw const FormatException('eligibility');
    }
    return SharingRestartRecord(
      restartId: id,
      state: state,
      eligibility: verdict,
      sourceReason: reason,
      requestedAtSec: at,
      quarantineId: q as String?,
      outcome: o as String?,
      failedStarts: failed,
    ).._validate();
  }

  void _validate() {
    if (!_uuid.hasMatch(restartId)) throw const FormatException('restartId');
    if (requestedAtSec < 0) throw const FormatException('requestedAtSec');
    if (failedStarts < 0) throw const FormatException('failedStarts');
    if (isSharedHistory && !validSourceRef(sourceRef)) {
      throw const FormatException('sourceRef');
    }
    if (isUnboundLegacy && !isSharedHistory) {
      throw const FormatException('sourceRef');
    }
    if (isSharedHistory && (eligibility != null || sourceReason != null)) {
      throw const FormatException('eligibility');
    }
    final sourceVerdict =
        eligibility == SharingRestartVerdict.sourceMismatchDuringRecovery;
    if (sourceVerdict != (sourceReason != null)) {
      throw const FormatException('sourceReason');
    }
    final ok = switch (state) {
      SharingRestartRequestState.requested =>
        quarantineId == null && outcome == null,
      SharingRestartRequestState.applied =>
        quarantineId == restartId && outcome == SharingRestartOutcome.applied,
      SharingRestartRequestState.notApplied =>
        quarantineId == null &&
            (outcome == SharingRestartOutcome.nowHealthy ||
                SharingRestartRefusal.fromWire(outcome) != null ||
                (isSharedHistory &&
                    SharedHistoryRestartRefusal.values.any(
                      (r) => r.wire == outcome,
                    ))),
    };
    if (!ok) throw const FormatException('state');
  }
}

sealed class SharingRestartRequestRead {
  const SharingRestartRequestRead();
}

final class RestartRequestAbsent extends SharingRestartRequestRead {
  const RestartRequestAbsent();
}

final class RestartRequestPresent extends SharingRestartRequestRead {
  const RestartRequestPresent(this.record);
  final SharingRestartRecord record;
}

/// 읽지 못했거나 형식이 틀리다. 없음이 아니다.
final class RestartRequestUnreadable extends SharingRestartRequestRead {
  const RestartRequestUnreadable(this.reason);

  /// `request_unreadable` | `request_malformed`.
  final String reason;
}

enum InitialRestartInstall { installed, alreadyRequested, unreadable }

typedef _InitialRestartInstaller =
    Future<InitialRestartInstall> Function(
      SharingRestartRequestStore,
      SharingRestartRecord,
    );

final class SharingRestartRequestStore {
  SharingRestartRequestStore({String? noBackupRoot})
    : _root = noBackupRoot,
      _installInitial = noBackupRoot == null ? _installInOwner : _installInFile;

  static const directory = 'sharing-restart';
  static const fileName = 'request.json';
  final String? _root;
  final _InitialRestartInstaller _installInitial;

  /// 루트는 OWNER가 확정한 no-backup 루트다(creation-scope family 디렉터리의 부모, `dbNoBackupRoot`).
  Future<File> file() async {
    final root = _root ?? p.dirname(await CreationScopeRoots.resolve());
    return File(p.join(root, directory, fileName));
  }

  Future<SharingRestartRequestRead> read() async {
    final File target;
    try {
      target = await file();
      // 요청 기록은 앱이 원자 교체로 쓰는 일반 파일이다. 폴더나 파일 자리에 링크가 있으면 따라 읽지 않고 읽기
      // 실패로 다룬다(OWNER `RestartRequest.read`와 같은 판정 — native는 그때 제어를 닫는다).
      if (await FileSystemEntity.type(target.parent.path, followLinks: false) ==
          FileSystemEntityType.link) {
        return const RestartRequestUnreadable('request_unreadable');
      }
      if (!await CreationScopeRecord.slotExists(target)) {
        return const RestartRequestAbsent();
      }
      if (await FileSystemEntity.type(target.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return const RestartRequestUnreadable('request_unreadable');
      }
    } catch (_) {
      return const RestartRequestUnreadable('request_unreadable');
    }
    final List<int> bytes;
    try {
      bytes = await target.readAsBytes();
    } catch (_) {
      return const RestartRequestUnreadable('request_unreadable');
    }
    // 바이트로 읽어 직접 해독한다(PARITY-2, OWNER `RestartRequest.parse`와 같은 판정). Dart의 UTF-8 해독기는
    // 앞의 BOM을 조용히 지우므로 먼저 거절한다 — 우리 쓰기로는 BOM이 생기지 않는다. UTF-8이 아닌 바이트도
    // 형식 위반이다(해독기 allowMalformed: false).
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF &&
        bytes[1] == 0xBB &&
        bytes[2] == 0xBF) {
      return const RestartRequestUnreadable('request_malformed');
    }
    final String raw;
    try {
      raw = utf8.decode(bytes);
    } on FormatException {
      return const RestartRequestUnreadable('request_malformed');
    }
    try {
      return RestartRequestPresent(
        SharingRestartRecord.fromWire(jsonDecode(raw)),
      );
    } on FormatException {
      return const RestartRequestUnreadable('request_malformed');
    }
  }

  /// 원자 교체로 쓴다. 실패는 그대로 던진다(호출자는 "확인됨"으로 다루지 않는다).
  Future<void> write(SharingRestartRecord record) async {
    await PrivateFiles.writeText(await file(), jsonEncode(record.toWire()));
  }

  /// The default store shares the OWNER's initial request slot with V4.
  Future<InitialRestartInstall> installLegacy(
    SharingRestartRecord record,
  ) async {
    if (record.sourceRef != null ||
        record.state != SharingRestartRequestState.requested ||
        record.failedStarts != 0) {
      throw const FormatException('sharing_restart_initial_request');
    }
    return _installInitial(this, record);
  }

  static Future<InitialRestartInstall> _installInOwner(
    SharingRestartRequestStore _,
    SharingRestartRecord record,
  ) async {
    const method = TransferChannel.restartConfirm;
    final reply = await DatabaseStorage.channel.invokeMethod<String>(
      method,
      TransferChannel.arguments(method, {
        'request': jsonEncode(record.toWire()),
      }),
    );
    return switch (reply) {
      'installed' => InitialRestartInstall.installed,
      'already_requested' => InitialRestartInstall.alreadyRequested,
      'unreadable' => InitialRestartInstall.unreadable,
      _ => throw const FormatException('sharing_restart_initial_reply'),
    };
  }

  /// Installs into the explicitly injected filesystem slot.
  static Future<InitialRestartInstall> _installInFile(
    SharingRestartRequestStore store,
    SharingRestartRecord record,
  ) async {
    final old = await store.read();
    if (old is RestartRequestUnreadable) {
      return InitialRestartInstall.unreadable;
    }
    if (old is RestartRequestPresent &&
        old.record.state == SharingRestartRequestState.requested) {
      return InitialRestartInstall.alreadyRequested;
    }
    await store.write(record);
    return InitialRestartInstall.installed;
  }
}
