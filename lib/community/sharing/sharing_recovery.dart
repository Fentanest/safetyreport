// "동의는 했는데 막혔던" 사용자의 안내 1회·확인 뒤 시작 (FLOW).
//
// 작업 재개는 계정·동의·자료 범위와 현재 연결을 대조할 수 있는 확인 기록만 쓴다.
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/community_auth_config.dart';
import '../../services/community_auth_service.dart';
import '../../services/local_db_service.dart';
import '../community_store.dart';
import '../diagnostics/runtime_diagnostics.dart';
import '../gate/community_gate.dart';
import 'first_share_confirmation.dart';
import 'sharing_assembly.dart';

/// "동의는 했는데 막혔던" 사용자의 안내 1회·확인 뒤 시작.
/// 확인한 범위의 첫 전체 확인을 복구한다. 작업의 중복 방지는 전송 작업 저장소가 맡는다.
class SharingRecovery {
  SharingRecovery._();

  static const confirmedKey = 'sharing_recovery_confirmed_v1';
  static const grantKey = 'sharing_recovery_grant_v1';

  static Future<void> recoverFirstJob({
    required CommunityGate gate,
    required CommunityStore store,
    required ShareUploadService uploads,
    required bool Function() current,
  }) async {
    final pending = await FirstShareConfirmation.read(store);
    if (pending == null || !current()) return;
    final scope = await gate.recoverFirstShare(store, pending);
    if (scope == null || !current()) return;
    final progress = await uploads.startOrResume(
      scope,
      reason: ShareUploadStartReason.recoverConfirmedStart,
    );
    if (progress != null) await pending.forget(store);
  }

  /// 안내를 보여줄 조건: 개인 사용 가능 + 과거 동의 증거 + 아직 확인·시작 없음.
  /// 이미 공유 중이어도(서버 허용) 첫 전체 확인이 끝나지 않았으면 보여준다.
  /// 전송 작업이 아직 붙지 않았으면 보이지 않는다(수동 공유 설정 화면이 맡는다).
  static Future<bool> shouldShow({
    required CommunityGate gate,
    CommunityStore? store,
    Future<String?> Function()? sessionFingerprint,
    Future<String?> Function()? sessionOwnerId,
    Future<String?> Function()? dbOwner,
    ShareUploadStarter? starter,
    ShareProgressReader? progressReader,
    String? officialUsername,
    String? localDatasetId,
  }) async {
    if (!gate.personalAllowed) return false;
    final effectiveStarter = starter ?? SharingStarter.starter;
    final effectiveReader = progressReader ?? SharingStarter.progressReader;
    if (effectiveStarter == null && effectiveReader == null) return false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (prefs.getBool(confirmedKey) == true) return false;
    if (prefs.getString(grantKey) != null) return false;
    final fingerprint =
        await (sessionFingerprint ??
            CommunityAuthService.instance.sessionFingerprint)();
    if (fingerprint == null) return false;
    final resolvedStore = store ?? await CommunityStore.open();
    final hasEvidence = await sharingConsentEvidence(
      store: resolvedStore,
      dbOwner:
          dbOwner ?? LocalDbService.dbOwner,
      sessionFingerprint: () async => fingerprint,
    );
    if (!hasEvidence) return false;
    // 업데이트 직후 게이트가 아직 확인 중이면(localCheckPending/isChecking) 과거 동의
    // 이력만으로 복구 카드를 띄우지 않는다. 확인이 끝나면 다음 평가에서 다시 본다(이슈 157).
    if (!gate.canEnter && (gate.localCheckPending || gate.isChecking)) {
      return false;
    }
    if (!gate.canEnter) return true;
    // 공유 중이어도 첫 전체 확인이 끝났는지 전송 쪽에 묻는다. 모르면 숨긴다.
    final grantId = gate.lastStatus?.consentGrantId;
    if (grantId == null ||
        grantId.isEmpty ||
        effectiveReader == null ||
        officialUsername == null ||
        officialUsername.isEmpty) {
      return false;
    }
    try {
      final ownerId =
          await (sessionOwnerId ??
              CommunityAuthService.instance.sessionUserId)();
      // 공유 계정 UUID를 읽지 못하면 scope를 만들지 않고 숨긴다.
      // 다음 기회에 다시 본다. NPE를 false로 바꾸지 않고 명시적으로 둔다.
      if (ownerId == null || ownerId.isEmpty) return false;
      final scope = await _scopeForGrant(
        store: resolvedStore,
        ownerId: ownerId,
        grantId: grantId,
        officialUsername: officialUsername,
        localDatasetId: localDatasetId,
      );
      // 범위를 못 만들면(예: 저장소 읽기 실패) 안내를 숨기고 다음 기회에 본다.
      if (scope == null) return false;
      final progress = await effectiveReader(scope);
      return !(progress?.collectionComplete ?? true);
    } catch (_) {
      return false;
    }
  }

  /// 확인 버튼: 서버에서 동의와 연결을 확인하고 그 범위로 공유를 시작한다.
  static Future<SharingRecoveryOutcome> confirm({
    required CommunityGate gate,
    required CommunityStore store,
    required String officialUsername,
    ShareUploadStarter? starter,
    Future<String?> Function()? sessionFingerprint,
    Future<String?> Function()? sessionOwnerId,
    String? localDatasetId,
    Future<void> Function(ShareUploadScope scope)? recordConsent,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(confirmedKey, true);
    final refreshed = await gate.refreshAfterChange();
    if (!refreshed) return SharingRecoveryOutcome.checkFailed;
    final blocker = _blocker(gate);
    if (blocker != null) return blocker;
    final grantId = gate.lastStatus?.consentGrantId;
    if (grantId == null || grantId.isEmpty) {
      return SharingRecoveryOutcome.needsConsent;
    }
    final fingerprint =
        await (sessionFingerprint ??
            CommunityAuthService.instance.sessionFingerprint)();
    if (fingerprint == null) return SharingRecoveryOutcome.failed;
    final ownerId =
        await (sessionOwnerId ??
            CommunityAuthService.instance.sessionUserId)();
    // 공유 계정 UUID를 읽지 못하면 시작하지 않는다. needsConsent(동의 없음)와
    // 구별되는 failed(읽기 실패)로 보여 다음 기회에 다시 시도한다.
    if (ownerId == null || ownerId.isEmpty) {
      return SharingRecoveryOutcome.failed;
    }
    final scope = await buildShareUploadScope(
      store: store,
      projectNamespace: projectNamespace(
        CommunityAuthConfig.fromEnvironment.supabaseUrl,
      ),
      sessionOwnerId: () async => ownerId,
      datasetKey: datasetKeyForOfficialId(officialUsername),
      consentGrantId: () => grantId,
      localDatasetId: localDatasetId,
    );
    if (scope == null) return SharingRecoveryOutcome.failed;
    FirstShareConfirmation? pending;
    try {
      if (recordConsent != null) {
        await recordConsent(scope);
      } else {
        pending = await gate.rememberFirstShareFromStatus(store, scope);
        final verified = pending == null
            ? await gate.recordConfirmedCaptureOrigin(store, scope) !=
                CaptureOriginRecordResult.refused
            : await gate.recoverFirstShare(store, pending) == scope;
        if (!verified) return SharingRecoveryOutcome.failed;
      }
    } catch (_) {
      return SharingRecoveryOutcome.failed;
    }
    final effectiveStarter = starter ?? SharingStarter.starter;
    if (effectiveStarter == null) return SharingRecoveryOutcome.pendingSetup;
    final progress = await effectiveStarter(
      scope,
      reason: ShareUploadStartReason.existingConsentRecoveryConfirmed,
    );
    if (progress == null) return SharingRecoveryOutcome.failed;
    if (pending != null) await pending.forget(store);
    await prefs.setString(grantKey, grantId);
    return SharingRecoveryOutcome.started;
  }

  /// 공유를 시작할 수 없게 막은 실제 이유. null이면 막힘 없음.
  /// 동의가 유효해도(canEnter) 쓰기 연결이 일시 오류가 아닌 이유로 막혔으면 공유를 시작했다고
  /// 끝내지 않는다 — 연결이 없어 업로드가 진행되지 않으므로 그 이유를 돌려주고 진단에 남긴다.
  static SharingRecoveryOutcome? _blocker(CommunityGate gate) {
    final writerBlock = gate.writerConnectionBlockCode;
    if (writerBlock != null) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.channel,
        RuntimeDiagStage.error,
        code: 'sharing_recovery_blocked',
      );
      return writerBlock == 'official_account_required'
          ? SharingRecoveryOutcome.needsOfficialLogin
          : SharingRecoveryBlocked(writerBlock);
    }
    if (gate.canEnter) return null;
    final state = gate.state.state;
    if (state == 'consent_required') return SharingRecoveryOutcome.needsConsent;
    return SharingRecoveryBlocked(state);
  }

  /// 시작 재시도(확인 뒤 죽었을 때 다음 시작·게이트 통과 때). 멱등하다.
  static Future<void> retryIfConfirmed({
    required CommunityGate gate,
    CommunityStore? store,
    required String officialUsername,
    ShareUploadStarter? starter,
  }) async {
    try {
      final effectiveStarter = starter ?? SharingStarter.starter;
      if (effectiveStarter == null) return;
      final resolvedStore = store ?? await CommunityStore.open();
      final pending = await FirstShareConfirmation.read(resolvedStore);
      if (pending == null) return;
      final scope = await gate.recoverFirstShare(resolvedStore, pending);
      if (scope == null ||
          scope.datasetKey != datasetKeyForOfficialId(officialUsername)) {
        return;
      }
      final progress = await effectiveStarter(
        scope,
        reason: ShareUploadStartReason.recoverConfirmedStart,
      );
      if (progress != null) {
        await pending.forget(resolvedStore);
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(grantKey, scope.consentGrantId);
      }
    } catch (_) {
      // 다음 기회에 다시 시도한다. 개인 사용은 계속된다.
    }
  }

  static Future<ShareUploadScope?> _scopeForGrant({
    required CommunityStore store,
    required String ownerId,
    required String grantId,
    required String officialUsername,
    String? localDatasetId,
  }) async {
    if (ownerId.isEmpty) return null;
    return buildShareUploadScope(
      store: store,
      projectNamespace: projectNamespace(
        CommunityAuthConfig.fromEnvironment.supabaseUrl,
      ),
      sessionOwnerId: () async => ownerId,
      datasetKey: datasetKeyForOfficialId(officialUsername),
      consentGrantId: () => grantId,
      localDatasetId: localDatasetId,
    );
  }

  /// D200 이행: 이번 업데이트에서 유효 동의자에게 전체 확인 1회를 시작한다.
  /// "업데이트만으로 추가 전체 크롤링 없음"은 이 결정으로 대체된다.
  /// 안내 없이 조용히 시작하는 것은 첫 전체 확인이 끝난 사용자뿐이다(진행 값으로
  /// 확인됨). 끝나지 않았으면 안내(shouldShow)가 맡고 여기서 시작하지 않는다.
  /// 영속 once 표식(`grantKey`)을 남겨 모든 resume·빌드 업데이트마다 새 job을
  /// 만들지 않는다. 기존 동의를 새 동의로 위장하지 않는다.
  /// 전송 쪽의 create-if-absent와 같은 grant 기준으로 맞춘다.
  static Future<void> migrateSilentlyIfNeeded({
    required CommunityGate gate,
    CommunityStore? store,
    required String officialUsername,
    ShareUploadStarter? starter,
    ShareProgressReader? progressReader,
    Future<String?> Function()? sessionFingerprint,
    Future<String?> Function()? sessionOwnerId,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (prefs.getString(grantKey) != null) return;
      if (prefs.getBool(confirmedKey) == true) return;
      final effectiveStarter = starter ?? SharingStarter.starter;
      final effectiveReader = progressReader ?? SharingStarter.progressReader;
      if (effectiveStarter == null || effectiveReader == null) return;
      final resolvedStore = store ?? await CommunityStore.open();
      final fingerprint =
          await (sessionFingerprint ??
              CommunityAuthService.instance.sessionFingerprint)();
      if (fingerprint == null || fingerprint.isEmpty) return;
      final ownerId =
          await (sessionOwnerId ??
              CommunityAuthService.instance.sessionUserId)();
      // 공유 계정 UUID를 읽지 못하면 시작하지 않는다. 다음 기회에 다시 본다.
      if (ownerId == null || ownerId.isEmpty) return;
      final hasEvidence = await sharingConsentEvidence(
        store: resolvedStore,
        dbOwner: LocalDbService.dbOwner,
        sessionFingerprint: () async => fingerprint,
      );
      if (!hasEvidence) return;
      final state = await gate.requireFresh();
      if (!state.canEnter) return;
      final grantId = gate.lastStatus?.consentGrantId;
      if (grantId == null || grantId.isEmpty) return;
      final scope = await _scopeForGrant(
        store: resolvedStore,
        ownerId: ownerId,
        grantId: grantId,
        officialUsername: officialUsername,
      );
      if (scope == null) return;
      try {
        if (await gate.recordConfirmedCaptureOrigin(resolvedStore, scope) ==
            CaptureOriginRecordResult.refused) {
          return;
        }
      } catch (_) {
        return;
      }
      final progress = await effectiveReader(scope);
      if (progress == null || !progress.collectionComplete) return;
      final started = await effectiveStarter(
        scope,
        reason: ShareUploadStartReason.existingConsentRecoveryConfirmed,
      );
      if (started != null) {
        await prefs.setString(grantKey, grantId);
      }
    } catch (_) {
      // 다음 기회에 다시 시도한다. 개인 사용은 계속된다.
    }
  }
}

/// 확인(안내) 뒤 공유 시작의 결과. 막힌 이유를 버리지 않는다 — 카드가 실제로 할 일을 보인다.
sealed class SharingRecoveryOutcome {
  const SharingRecoveryOutcome();

  /// 공유 시작 작업이 생겼다(또는 이미 있었다).
  static const started = SharingRecoveryStarted._();

  /// 서버에 유효 동의가 없다(동의가 다시 필요). 공유 설정 화면에서 다시 동의한다.
  static const needsConsent = SharingRecoveryNeedsConsent._();

  /// 안전신문고 로그인이 없어 공유를 시작할 수 없다(쓰기 연결 `official_account_required`).
  static const needsOfficialLogin = SharingRecoveryNeedsOfficialLogin._();

  /// 서버 상태를 지금 읽지 못했다. 다시 누르면 다시 확인한다.
  static const checkFailed = SharingRecoveryCheckFailed._();

  /// 전송 작업이 아직 붙지 않았다. 다음 업데이트 뒤에 이어서 할 수 있다.
  static const pendingSetup = SharingRecoveryPendingSetup._();

  /// 지금은 시작하지 못했다. 다음 기회에 다시 시도한다.
  static const failed = SharingRecoveryFailed._();
}

final class SharingRecoveryStarted extends SharingRecoveryOutcome {
  const SharingRecoveryStarted._();
}

final class SharingRecoveryNeedsConsent extends SharingRecoveryOutcome {
  const SharingRecoveryNeedsConsent._();
}

final class SharingRecoveryNeedsOfficialLogin extends SharingRecoveryOutcome {
  const SharingRecoveryNeedsOfficialLogin._();
}

final class SharingRecoveryCheckFailed extends SharingRecoveryOutcome {
  const SharingRecoveryCheckFailed._();
}

final class SharingRecoveryPendingSetup extends SharingRecoveryOutcome {
  const SharingRecoveryPendingSetup._();
}

final class SharingRecoveryFailed extends SharingRecoveryOutcome {
  const SharingRecoveryFailed._();
}

/// 게이트가 다른 이유로 막혔다(공식 계정 불일치·다른 기기 사용·쓰기 연결 충돌·카카오 로그인 등).
/// [code]는 게이트 상태 또는 쓰기 연결 실패 code — 카드는 그 code의 쉬운 안내를 보인다.
final class SharingRecoveryBlocked extends SharingRecoveryOutcome {
  const SharingRecoveryBlocked(this.code);
  final String code;

  @override
  bool operator ==(Object other) =>
      other is SharingRecoveryBlocked && other.code == code;

  @override
  int get hashCode => code.hashCode;
}
