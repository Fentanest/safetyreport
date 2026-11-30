import '../services/community_auth_service.dart';
import 'dart:io';
// 공용 저장소(community.db)와 그 위의 공유 조립. 앱 시작과 앱 안 회복이 같은 함수를 쓴다.
//
// 검수 3회차 P2: 앱 시작 때 공용 저장소 열기가 실패하면 게이트(저장소 없음)·서버 대기 판정·
// 업로드 일시정지·공유 판정·작업 배선·진행 보고·공유 작업 시작이 모두 빠진 채로 남았고, 앱 안에서
// 다시 조립하는 길이 없었다(재시작 말고는 회복 불가). 여기 함수들이 시작과 회복의 유일한 조립이다.
import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

import '../services/file_storage.dart' show TransferQuarantinePending;
import '../services/runner_legacy_transfer_evidence.dart';
import '../services/transfer_intake_runner.dart';
import 'backfill_progress.dart';
import 'cloud_availability.dart';
import 'community_store.dart';
import 'community_wiring.dart';
import 'creation_scope_record.dart';
import 'diagnostics/runtime_diagnostics.dart';
import 'gate/community_gate.dart';
import 'sharing/sharing_assembly.dart';
import 'sharing_restart_service.dart';
import 'upload_pause.dart';

/// 앱 안 회복의 결과.
sealed class CommunityRecovery {
  const CommunityRecovery();
}

/// 공유 조립이 설치돼 있다(이미 있었거나 이번에 회복했다).
final class CommunityRecovered extends CommunityRecovery {
  const CommunityRecovered();
}

/// 공용 저장소를 다시 열지 못했다(원래 오류는 진단 `community_db_open_failed`에 남았다).
final class CommunityStoreStillUnavailable extends CommunityRecovery {
  const CommunityStoreStillUnavailable();
}

/// 게이트에 지금 연 것과 **다른** 저장소가 붙어 있다 — 덮어 조립하지 않는다
/// (진단 `community_recovery_gate_store_present`). 같은 저장소가 붙어 있는 것은 중간에 멈춘
/// 회복이므로 이 결과가 아니라 이어서 조립한다.
final class CommunityRecoveryGateStorePresent extends CommunityRecovery {
  const CommunityRecoveryGateStorePresent();
}

abstract final class CommunityAssembly {
  /// 시작 실패 표시(진단 전송이 읽는다). 값은 실패 원인 code.
  static const bootstrapFailureKey = 'community_bootstrap_failure';

  /// 열기 실패의 진단 코드. OWNER 원 생성 기록의 typed 실패와 F6 전송 격리 대기는 각자의
  /// 코드로 남기고(하나의 열기 실패로 뭉치지 않는다), 그 밖의 오류만 `community_db_open_failed`다.
  /// [CreationScopeFailure]는 빠짐없이 나눈다(새 값이 생기면 여기서 컴파일이 멈춘다).
  static String openFailureCode(Object error) => switch (error) {
    TransferQuarantinePending() => 'community_transfer_quarantine_pending',
    // D274 §2.3: the restart step of this start did not finish (the record or claim failed); its own code.
    SharingRestartStepFailure(:final code) => code,
    CreationScopeException(:final code) => switch (code) {
      CreationScopeFailure.rootUnavailable =>
        'community_creation_root_unavailable',
      CreationScopeFailure.parentMissing => 'community_creation_parent_missing',
      CreationScopeFailure.recordUnreadable =>
        'community_creation_record_unreadable',
      CreationScopeFailure.recordMalformed =>
        'community_creation_record_malformed',
      CreationScopeFailure.recordForeign => 'community_creation_record_foreign',
      CreationScopeFailure.writeFailed => 'community_creation_write_failed',
      CreationScopeFailure.installationUnavailable =>
        'community_creation_installation_unavailable',
    },
    _ => 'community_db_open_failed',
  };

  /// 공용 저장소를 연다. 실패하면 오류 종류별 코드([openFailureCode])로 진단을 남기고, 같은 코드를
  /// 시작 실패 표시([bootstrapFailureKey])에 싣는다. 성공하면 표시를 지운다.
  static Future<CommunityStore?> openStore({
    Future<CommunityStore> Function()? open,
  }) async {
    final CommunityStore store;
    try {
      store = await (open ?? CommunityStore.open)();
    } catch (error) {
      final code = openFailureCode(error);
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        code: code,
        error: error,
      );
      unawaited(
        SharedPreferences.getInstance().then(
          (p) => p.setString(bootstrapFailureKey, code),
        ),
      );
      return null;
    }
    unawaited(
      SharedPreferences.getInstance().then(
        (p) => p.remove(bootstrapFailureKey),
      ),
    );
    return store;
  }

  /// Open with the foreground's recorded F6 decision.
  static Future<CommunityStore> openStartupStore({
    Future<CommunityStore> Function()? open,
  }) async {
    final transfer = MainProcessTransferEvidence.outcome ??
        (throw StateError('legacy_transfer_intake_unavailable'));
    if (!transfer.communityAllowed) {
      throw transfer.failure ?? StateError('transfer_quarantine_open');
    }
    return (open ?? CommunityStore.open)();
  }

  /// 저장소에 기대는 앱 전역 준비: 서버 대기 판정. 기록된 대기 시각을 읽은 뒤에 설치한다
  /// (읽기가 실패하면 설치하지 않아, 앱 안 회복이 다시 시도한다).
  static Future<void> prepareStoreServices(CommunityStore store) async {
    final cloud = CloudAvailability(
      store,
      CommunityAuthService.instance.config.supabaseUrl,
    );
    await cloud.deadline();
    CloudAvailability.shared = cloud;
  }

  /// 공유 조립(FLOW 단일 입구): 판정 설치 → 작업 배선 → 인증 복원 → 진행 보고 시작.
  /// 게이트의 새 판정을 서버 확인으로 잇는다. 전송·제어 갈래는 조립된 서비스를 읽기만 한다.
  static Future<void> assembleSharing({
    required CommunityStore store,
    required CommunityGate gate,
  }) async {
    // 판정 설치와 작업 배선(재전송·업로드·원문 보충 등)을 한 동기 구간에서 한다: wire가 넘겨받은
    // 판정을 먼저 설치하고 이어서 hook을 붙인다(사이에 await 없음). 그래서 판정이 보이는 순간
    // 공유 작업 연결도 끝나 있다 — 공유 작업 시작이 그 사이에 끼어 미연결 hook(예: 재전송의
    // resend_fine_estimate_unwired)을 보는 순서가 없다.
    //
    // 앞 조립의 wire가 도중에 멈춰 판정만 설치돼 있으면 그 판정을 그대로 쓴다: 새 판정으로
    // 바꾸면 앞 wire가 띄운 백그라운드 확인이 판정 교체(sharing_scope_changed)를 만난다.
    final judge =
        SharingScope.service ??
        assembleSharingStatus(
          store: store,
          requireFreshSharing: gate.requireFreshSharing,
        );
    CommunityWiring.wire(
      communityGate: gate,
      store: store,
      assembledSharingStatus: judge,
      deferStartupDiagnostics: true,
    );
    // wire가 돌아온 같은 동기 구간에서 완료를 표시한다 — wire 뒤에 던질 단계가 끼어 다음 회복이
    // wire를 다시 도는 길이 없다.
    _sharingAssembled = true;
    await gate.restoreStartupAuthentication();
    unawaited(CommunityWiring.startRestoredDiagnostics(judge));
    if (Platform.isAndroid) {
      unawaited(CommunityWiring.resumeStoredReconfirmation(store, CommunityAuthService.instance));
    }
    // 사용자 조치 알림 판단(8절)과 진행 보고 start(4-1, 연결이 있고 중지·잠금이 아닐 때만 보낸다).
    unawaited(BackfillProgress.report(store, start: true));
  }

  /// 공유 조립(판정 설치 + 작업 배선)이 끝났는가. 시작이든 회복이든 [assembleSharing]이 끝나야 참.
  static bool _sharingAssembled = false;

  /// 회복이 시작됐으나 끝까지 가지 못했다(중간 단계가 던짐). 다음 회복이 남은 단계를 잇는다.
  static bool _recoveryUnfinished = false;

  @visibleForTesting
  static void resetForTest() {
    _sharingAssembled = false;
    _recoveryUnfinished = false;
    _recovering = null;
  }

  static Future<CommunityRecovery>? _recovering;

  /// 앱 안 회복: 시작 때 공용 저장소를 열지 못해 공유 조립이 없으면, 저장소를 다시 열어 시작과
  /// 같은 순서·같은 함수로 조립하고 공유 작업을 시작한다. 동시에 여러 번 불려도 진행 중인 회복
  /// 하나를 함께 기다린다(조립·작업 시작은 한 번).
  ///
  /// 되풀이할 수 있다(검수 4회차 P2): 단계가 중간에 던지면 그 예외를 호출자에게 그대로 내고,
  /// 다음 회복이 끝난 단계는 건너뛰고 남은 단계를 잇는다. 게이트에 붙은 같은 저장소는 모순이
  /// 아니라 멈춘 회복의 흔적이다(붙인 값 자체는 맞으므로 되돌리지 않는다).
  static Future<CommunityRecovery> recoverInApp({
    required CommunityGate gate,
    required Future<void> Function()? startSharingWork,
    Future<CommunityStore> Function()? open,
    bool refreshOnAttach = true,
  }) {
    if (open == null && gate.sharingStartup != null && gate.readySharedStore == null) {
      return Future.value(const CommunityStoreStillUnavailable());
    }
    return _recovering ??= _recover(
      gate: gate,
      startSharingWork: startSharingWork,
      open: open,
      refreshOnAttach: refreshOnAttach,
    ).whenComplete(() => _recovering = null);
  }

  /// Run only the shared startup path after the personal app is installed.
  /// The gate's normal status polling never owns this retry.
  static Future<void> startForeground({
    required CommunityGate gate,
    required Future<void> Function() startSharingWork,
    Future<TransferIntakeOutcome> Function(void Function() waiting)? runTransfer,
    Future<CommunityStore> Function()? open,
  }) async {
    // First setup needs the prepared store for the existing configuration
    // save. Scheduling and cancellation are follow-on work, even if the
    // user finishes choosing a mode while the store is being prepared.
    final firstSetup = gate.appMode == 'unselected';
    var transferReady = false;
    var mayRetry = true;
    var phase = SharingStartupPhase.preparing;
    void publish(SharingStartupPhase next) {
      phase = next;
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.bootstrap,
        RuntimeDiagStage.observed,
        code: 'sharing_startup',
        phase: next.name,
      );
      gate.publishSharingStartup(next);
    }

    Future<TransferIntakeOutcome> read() {
      void waiting() => publish(SharingStartupPhase.waitingForWorker);
      return (runTransfer?.call(waiting) ??
          TransferIntakeRunner(onWorkerWait: waiting).run());
    }

    Future<CommunityStore> openAfterTransfer() async {
      if (!transferReady) {
        var transfer = await read();
        if (transfer.canReobserveAtStartup) {
          publish(SharingStartupPhase.changedFamily);
          transfer = await read();
        }
        SharingRestartService.instance.loadStartup(transfer);
        if (!transfer.communityAllowed) {
          mayRetry = transfer.canReobserveAtStartup;
          if (!mayRetry) gate.retrySharingStartup = null;
          publish(mayRetry ? SharingStartupPhase.changedFamily : SharingStartupPhase.unavailable);
          throw transfer.failure!;
        }
        MainProcessTransferEvidence.record(transfer);
        transferReady = true;
      }
      return openStartupStore(open: open);
    }

    Future<void> attempt() async {
      if (!mayRetry || _recovering != null || phase == SharingStartupPhase.ready) return;
      publish(SharingStartupPhase.preparing);
      try {
        final result = await recoverInApp(
          gate: gate,
          startSharingWork: firstSetup ? null : startSharingWork,
          open: openAfterTransfer,
          refreshOnAttach: false,
        );
        if (result is CommunityRecovered) {
          gate.retrySharingStartup = null;
          publish(SharingStartupPhase.ready);
          await gate.refreshNow(silent: true);
        } else if (phase != SharingStartupPhase.changedFamily) {
          publish(SharingStartupPhase.unavailable);
        }
      } catch (error) {
        RuntimeDiagnostics.emit(
          RuntimeDiagEvent.channel, RuntimeDiagStage.error,
          code: 'community_recovery_failed', error: error,
        );
        publish(SharingStartupPhase.unavailable);
      }
      if (firstSetup && phase == SharingStartupPhase.ready) {
        try {
          await startSharingWork();
        } catch (error) {
          RuntimeDiagnostics.emit(
            RuntimeDiagEvent.channel, RuntimeDiagStage.error,
            code: 'deferred_start_failed', error: error,
          );
        }
      }
    }

    gate.retrySharingStartup = attempt;
    await attempt();
  }

  static Future<CommunityRecovery> _recover({
    required CommunityGate gate,
    required Future<void> Function()? startSharingWork,
    Future<CommunityStore> Function()? open,
    required bool refreshOnAttach,
  }) async {
    if (_sharingAssembled && !_recoveryUnfinished) {
      return const CommunityRecovered();
    }
    final store = await openStore(open: open);
    if (store == null) return const CommunityStoreStillUnavailable();
    _recoveryUnfinished = true;
    switch (await gate.attachStore(
      store,
      refresh: refreshOnAttach,
      prepare: () async {
        if (!identical(CloudAvailability.shared?.store, store)) {
          await prepareStoreServices(store);
        }
      },
    )) {
      case GateStoreAttach.attached:
      case GateStoreAttach.sameStore:
        break;
      case GateStoreAttach.otherStore:
        return _gateStorePresent();
    }
    await UploadPause.read(store);
    if (!_sharingAssembled) {
      await assembleSharing(store: store, gate: gate);
    } else {
      await gate.restoreStartupAuthentication();
    }
    await startSharingWork?.call();
    _recoveryUnfinished = false;
    return const CommunityRecovered();
  }

  static CommunityRecovery _gateStorePresent() {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      code: 'community_recovery_gate_store_present',
    );
    return const CommunityRecoveryGateStorePresent();
  }
}
