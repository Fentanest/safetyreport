// D274 "공유 새로 시작" — 살아 있는 프로세스 쪽(설계 v4.5 §1.2·§1.3·§2.1·§2.7). 화면 상태 하나를 들고
// (`state`), 멈춘 공유 화면에서 제안 판정을 하고(`evaluate`), 사용자가 확인하면 확인 기록만 쓴다(`confirm`).
// 이 프로세스에서는 아무것도 옮기지 않는다 — 다음 시작의 main() 단계가 다시 판정하고 옮긴다(case 51).
//
// 실패를 삼키지 않는다: 판독 실패는 "알 수 없음"(제안 0)이고, 확인 기록 쓰기 실패는 승인된 문구(D273 둘째)로
// 보이며 error 진단을 남긴다. 원시 행·계정 값은 진단에 넣지 않는다.
import 'dart:io';
import 'dart:math' show Random;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show getDatabasesPath, Database;

import '../services/control_bootstrap_inspection.dart';
import '../services/sharing_restart_facts.dart';
import '../services/sharing_restart_judge.dart';
import '../services/sharing_restart_native.dart';
import '../services/sharing_restart_request.dart';
import '../services/sqlite_connection.dart';
import '../services/transfer_intake.dart';
import '../services/runner_legacy_transfer_evidence.dart';
import '../services/transfer_intake_runner.dart';
import 'community_store.dart' show communityStoreFileName;
import 'diagnostics/runtime_diagnostics.dart';
import 'sharing_restart_state.dart';

/// 카카오 연결 끊김 확인(D298). 이 브랜치에는 아직 그 확인이 없어 주입으로 받는다(보고서 열린 항목).
typedef RestartUnlinkProbe = Future<RestartUnlinkCheck> Function();

final class SharingRestartService {
  SharingRestartService({
    SharingRestartNative? native,
    SharingRestartRequestStore? requests,
    Future<SharingRestartFacts> Function()? readFacts,
    this.unlinkProbe,
    String Function()? newId,
    int Function()? nowSec,
    bool? android,
    TransferDecision? Function()? startupDecision,
  }) : _native = native ?? ChannelSharingRestartNative(),
       _requests = requests ?? SharingRestartRequestStore(),
       _readFactsOverride = readFacts,
       _newId = newId,
       _nowSec =
           nowSec ??
           (() => DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000),
       _android = android ?? Platform.isAndroid,
       _startupDecision =
           startupDecision ??
           (() => MainProcessTransferEvidence.outcome?.decision);

  static final instance = SharingRestartService();

  final SharingRestartNative _native;
  final SharingRestartRequestStore _requests;
  final Future<SharingRestartFacts> Function()? _readFactsOverride;
  final RestartUnlinkProbe? unlinkProbe;
  final String Function()? _newId;
  final int Function() _nowSec;
  final bool _android;
  final TransferDecision? Function() _startupDecision;

  /// 화면이 그리는 상태. null = 그릴 것 없음.
  final state = ValueNotifier<CommunityRestartState?>(null);

  /// 이번 제안의 판정(확인 때 기록에 남긴다).
  RestartOffered? _offered;
  Future<void>? _evaluating;

  bool _startupLoaded = false;

  /// 이번 시작의 재시작 단계 결과를 화면 상태로 한 번 옮긴다(main이 기록한 F6 결과, main.dart는 고치지 않는다).
  /// 이번 시작에 적용·미적용된 것만 남긴다. 이미 판정한 상태가 있으면 덮지 않는다.
  void loadStartup([TransferIntakeOutcome? outcome]) {
    if (_startupLoaded) return;
    final o = outcome ?? MainProcessTransferEvidence.outcome;
    if (o == null) return;
    _startupLoaded = true;
    state.value ??= startupState(o.restart);
  }

  /// 시작 단계 결과 → 화면 상태(설계 §2.4 보탬 ①·②).
  @visibleForTesting
  static CommunityRestartState? startupState(SharingRestartStep step) =>
      switch (step) {
        RestartStepNone() || RestartStepApplied() => null,
        // 이제 정상: 멈춤 문구를 보이지 않는다.
        RestartStepNotApplied(reason: null) => null,
        RestartStepNotApplied(:final reason?) => CommunityRestartNotApplied(
          reason,
        ),
        RestartStepFailed(:final failure)
            when failure.code == SharingRestartStepFailure.requestUnreadable =>
          const CommunityRestartRequestUnreadable(),
        // 확인 기록은 `requested`로 남아 다음 시작이 다시 한다. 첫 실패만 "다시 열면 새로 시작돼요"가 맞는 약속이다.
        RestartStepFailed(failedStarts: 1) =>
          const CommunityRestartPendingRelaunch(),
        RestartStepFailed() => const CommunityRestartRepeatedFailure(),
      };

  /// 멈춘 공유 화면에서 제안할지 판정한다. 이미 확인했거나(다음 시작 대기) 시작 단계 결과를 보이는 중이면
  /// 다시 판정하지 않는다. 같은 때 두 번 불리면 하나로 묶는다.
  Future<void> evaluate() =>
      _evaluating ??= _evaluate().whenComplete(() => _evaluating = null);

  Future<void> _evaluate() async {
    loadStartup();
    final current = state.value;
    if (current is CommunityRestartPendingRelaunch ||
        current is CommunityRestartRequestUnreadable ||
        current is CommunityRestartRepeatedFailure ||
        current is CommunityRestartNotApplied) {
      return;
    }
    final pending = await _requests.read();
    switch (pending) {
      case RestartRequestPresent(:final record)
          when record.state == SharingRestartRequestState.requested:
        state.value = record.failedStarts >= 2
            ? const CommunityRestartRepeatedFailure()
            : const CommunityRestartPendingRelaunch();
        return;
      case RestartRequestUnreadable():
        state.value = const CommunityRestartRequestUnreadable();
        return;
      default:
    }
    final native = await _native.eligibility();
    var facts = await _readFacts();
    var offer = judgeRestartOffer(native, facts);
    // 총괄 결정 2: 끊김 확인이 "알 수 없음"이면 한 번 더 확인한다(그래도 모르면 그대로 제안).
    if (offer is RestartOffered && facts.unlink == RestartUnlinkCheck.unknown) {
      facts = _withUnlink(facts, await _probeUnlink());
      offer = judgeRestartOffer(native, facts);
    }
    switch (offer) {
      case RestartOffered():
        _offered = offer;
        state.value = CommunityRestartOffered(offer.verdict);
      case RestartNeedsDeletionFirst():
        _offered = null;
        state.value = const CommunityRestartDeletionFirst();
      case RestartNotOffered() ||
          RestartOfferUnknown() ||
          RestartNeedsUnlinkHandling():
        // 제안하지 않는다. 끊김 처리(D290·D296)는 그 담당 흐름이 보인다.
        _offered = null;
        if (state.value is CommunityRestartOffered ||
            state.value is CommunityRestartDeletionFirst) {
          state.value = null;
        }
    }
  }

  /// 사용자가 확인 창에서 [새로 시작]을 눌렀다. 확인 기록만 쓴다(옮기는 것 0). 쓰기 실패는 "확인됨"이 아니다:
  /// 승인된 D273 둘째 문구로 보이고(`CommunityRestartNotApplied`가 그 글을 그린다) error 진단을 남긴다.
  ///
  /// 진행 중 보호(R2 수리 1회차): 쓰는 동안 다시 불리면 같은 쓰기를 기다린다(기록은 한 번만 쓴다). 끝난 뒤에는
  /// 제안이 비워져 다시 불려도 쓰지 않는다.
  Future<void> confirm() =>
      _confirming ??= _confirm().whenComplete(() => _confirming = null);
  Future<void>? _confirming;

  Future<void> _confirm() async {
    final offered = _offered;
    if (offered == null) return;
    try {
      await _requests.write(
        SharingRestartRecord.requested(
          restartId: (_newId ?? _uuidV4)(),
          eligibility: offered.verdict,
          sourceReason: offered.sourceReason,
          requestedAtSec: _nowSec(),
        ),
      );
    } catch (error) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        code: 'sharing_restart_request_write_failed',
        error: error,
      );
      _offered = null;
      state.value = const CommunityRestartConfirmFailed();
      return;
    }
    _offered = null;
    state.value = const CommunityRestartPendingRelaunch();
  }

  Future<RestartUnlinkCheck> _probeUnlink() async {
    final probe = unlinkProbe;
    if (probe == null) return RestartUnlinkCheck.notChecked;
    try {
      return await probe();
    } catch (_) {
      return RestartUnlinkCheck.unknown;
    }
  }

  static SharingRestartFacts _withUnlink(
    SharingRestartFacts f,
    RestartUnlinkCheck unlink,
  ) => SharingRestartFacts(
    android: f.android,
    transferBlock: f.transferBlock,
    personalChange: f.personalChange,
    communityFile: f.communityFile,
    dbIncarnation: f.dbIncarnation,
    authorityDbUuid: f.authorityDbUuid,
    deletionPending: f.deletionPending,
    officialScopePending: f.officialScopePending,
    unlink: unlink,
  );

  Future<SharingRestartFacts> _readFacts() async {
    final override = _readFactsOverride;
    if (override != null) return override();
    final path = p.join(await getDatabasesPath(), communityStoreFileName);
    TransferRead personal;
    try {
      personal = personalChangeFrom(
        await inspectControlBootstrapSources(communityPath: path),
      );
    } catch (_) {
      personal = TransferRead.unreadable;
    }
    final community = await readLiveCommunityFacts(path);
    final decision = _startupDecision();
    return SharingRestartFacts(
      android: _android,
      transferBlock: decision == null
          ? SharingRestartRefusal.transferUnresolved
          : transferBlockFrom(decision),
      personalChange: personal,
      communityFile: community.file,
      dbIncarnation: community.dbIncarnation,
      authorityDbUuid: community.authority,
      deletionPending: community.deletion,
      officialScopePending: community.official,
      unlink: await _probeUnlink(),
    );
  }

  static String _uuidV4() {
    final r = Random.secure();
    final b = List<int>.generate(16, (_) => r.nextInt(256));
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    final h = b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-'
        '${h.substring(16, 20)}-${h.substring(20)}';
  }
}

/// 살아 있는 프로세스에서 community.db를 읽기 전용으로 읽은 사실(같은 해석기: authorityFromRows·
/// deletionPendingFromMeta). 열기·질의 실패는 모두 unreadable.
@visibleForTesting
Future<
  ({
    TransferRead file,
    RestartFactValue dbIncarnation,
    RestartFactValue authority,
    TransferRead deletion,
    TransferRead official,
  })
>
readLiveCommunityFacts(String path) async {
  const unreadable = (
    file: TransferRead.unreadable,
    dbIncarnation: RestartFactValue.unreadable(),
    authority: RestartFactValue.unreadable(),
    deletion: TransferRead.unreadable,
    official: TransferRead.unreadable,
  );
  final bool exists;
  try {
    exists = await File(path).exists();
  } catch (_) {
    return unreadable;
  }
  if (!exists) {
    return (
      file: TransferRead.absent,
      dbIncarnation: const RestartFactValue.absent(),
      authority: const RestartFactValue.absent(),
      deletion: TransferRead.absent,
      official: TransferRead.absent,
    );
  }
  final Database db;
  try {
    db = await openAppDatabase(path, readOnly: true, singleInstance: false);
  } catch (_) {
    return unreadable;
  }
  try {
    final inc = await db.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: ['db_incarnation'],
    );
    final RestartFactValue dbIncarnation;
    if (inc.isEmpty) {
      dbIncarnation = const RestartFactValue.absent();
    } else if (inc.length == 1 &&
        inc.single['value'] is String &&
        (inc.single['value'] as String).isNotEmpty) {
      dbIncarnation = RestartFactValue.present(inc.single['value'] as String);
    } else {
      dbIncarnation = const RestartFactValue.unreadable();
    }
    final table = (await db.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='auth_authority'",
    )).isNotEmpty;
    final rows = table
        ? await db.query('auth_authority', where: 'id=1')
        : const <Map<String, Object?>>[];
    final deletion = await db.rawQuery(
      "SELECT key, value FROM meta WHERE substr(key,1,17)='deletion_pending:'",
    );
    // A close failure is not "read": the facts are kept only after a clean close.
    await db.close();
    final facts = communityFactsFromRows(
      TransferCommunityRows.present(
        authorityTable: table,
        authority: rows,
        deletionPending: deletion,
      ),
    );
    return (
      file: TransferRead.present,
      dbIncarnation: dbIncarnation,
      authority: facts.authorityDbUuid,
      deletion: facts.deletionPending,
      official: facts.officialScopePending,
    );
  } catch (_) {
    if (db.isOpen) {
      try {
        await db.close();
      } catch (_) {
        // Already unreadable; the close failure does not change the answer.
      }
    }
    return unreadable;
  }
}
