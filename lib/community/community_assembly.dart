// 공용 저장소(community.db)와 그 위의 공유 조립. 앱 시작과 앱 안 회복이 같은 함수를 쓴다.
//
// 검수 3회차 P2: 앱 시작 때 공용 저장소 열기가 실패하면 게이트(저장소 없음)·서버 대기 판정·
// 업로드 일시정지·공유 판정·작업 배선·진행 보고·공유 작업 시작이 모두 빠진 채로 남았고, 앱 안에서
// 다시 조립하는 길이 없었다(재시작 말고는 회복 불가). 여기 함수들이 시작과 회복의 유일한 조립이다.
import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';

import '../services/community_auth_config.dart';
import 'backfill_progress.dart';
import 'cloud_availability.dart';
import 'community_store.dart';
import 'community_wiring.dart';
import 'diagnostics/runtime_diagnostics.dart';
import 'gate/community_gate.dart';
import 'sharing/sharing_assembly.dart';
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

/// 공유 판정은 없는데 게이트에는 이미 저장소가 붙어 있다 — 시작 조립과 맞지 않는 상태라
/// 다른 저장소로 덮어 조립하지 않는다(진단 `community_recovery_gate_store_present`).
final class CommunityRecoveryGateStorePresent extends CommunityRecovery {
  const CommunityRecoveryGateStorePresent();
}

abstract final class CommunityAssembly {
  /// 시작 실패 표시(진단 전송이 읽는다). 값은 실패 원인 code.
  static const bootstrapFailureKey = 'community_bootstrap_failure';

  /// 공용 저장소를 연다. 실패하면 원래 오류 종류를 진단(`community_db_open_failed`)에 남기고
  /// 시작 실패 표시를 남긴다. 성공하면 표시를 지운다.
  static Future<CommunityStore?> openStore({
    Future<CommunityStore> Function()? open,
  }) async {
    final CommunityStore store;
    try {
      store = await (open ?? CommunityStore.open)();
    } catch (error) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        code: 'community_db_open_failed',
        error: error,
      );
      unawaited(
        SharedPreferences.getInstance().then(
          (p) => p.setString(bootstrapFailureKey, 'community_db_open_failed'),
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

  /// 저장소에 기대는 앱 전역 준비: 서버 대기 판정.
  static Future<void> prepareStoreServices(CommunityStore store) async {
    final cloud = CloudAvailability(
      store,
      CommunityAuthConfig.fromEnvironment.supabaseUrl,
    );
    CloudAvailability.shared = cloud;
    await cloud.deadline();
  }

  /// 공유 조립(FLOW 단일 입구): 판정 설치 → 작업 배선 → 진행 보고 시작.
  /// 게이트의 새 판정을 서버 확인으로 잇는다. 전송·제어 갈래는 조립된 서비스를 읽기만 한다.
  static Future<void> assembleSharing({
    required CommunityStore store,
    required CommunityGate gate,
  }) async {
    await installSharingScope(
      store: store,
      requireFreshSharing: () => gate.requireFresh(),
    );
    // 조립된 서비스를 wire에 넘긴다 — wire가 설치·bind·starter를 붙인다.
    // (먼저 wire하면 service가 없어 bind·starter가 빠진다.)
    CommunityWiring.wire(
      communityGate: gate,
      store: store,
      assembledSharingStatus: SharingScope.service,
    );
    // 사용자 조치 알림 판단(8절)과 진행 보고 start(4-1, 연결이 있고 중지·잠금이 아닐 때만 보낸다).
    unawaited(BackfillProgress.report(store, start: true));
  }

  static Future<CommunityRecovery>? _recovering;

  /// 앱 안 회복: 시작 때 공용 저장소를 열지 못해 공유 조립이 없으면, 저장소를 다시 열어 시작과
  /// 같은 순서·같은 함수로 조립하고 공유 작업을 시작한다. 동시에 여러 번 불려도 진행 중인 회복
  /// 하나를 함께 기다린다(조립·작업 시작은 한 번).
  static Future<CommunityRecovery> recoverInApp({
    required CommunityGate gate,
    required Future<void> Function() startSharingWork,
    Future<CommunityStore> Function()? open,
  }) => _recovering ??= _recover(
    gate: gate,
    startSharingWork: startSharingWork,
    open: open,
  ).whenComplete(() => _recovering = null);

  static Future<CommunityRecovery> _recover({
    required CommunityGate gate,
    required Future<void> Function() startSharingWork,
    Future<CommunityStore> Function()? open,
  }) async {
    if (SharingScope.service != null) return const CommunityRecovered();
    if (gate.hasStore) return _gateStorePresent();
    final store = await openStore(open: open);
    if (store == null) return const CommunityStoreStillUnavailable();
    await prepareStoreServices(store);
    if (await gate.attachStore(store) == GateStoreAttach.alreadyAttached) {
      return _gateStorePresent();
    }
    await UploadPause.read(store);
    await assembleSharing(store: store, gate: gate);
    await startSharingWork();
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
