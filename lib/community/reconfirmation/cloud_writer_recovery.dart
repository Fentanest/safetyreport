import 'package:shared_preferences/shared_preferences.dart';

import '../../services/app_prefs_keys.dart';
import '../../services/community_auth_service.dart';
import '../../services/local_db_service.dart';
import '../../services/db_failure.dart';
import '../auth/auth_commit_fence.dart';
import '../campaign/control/legacy_adoption_intake.dart';
import '../community_store.dart';
import '../creation_scope_record.dart';
import '../diagnostics/runtime_diagnostics.dart';
import '../gate/access_evidence.dart';
import '../gate/community_account_client.dart';
import '../gate/gate_state.dart';
import 'post_bind_reapproval.dart';
import 'reconfirmation_execution.dart';

typedef CloudWriterRecovery = ({ReconfirmationStatus? status, bool retry});

bool _retainedCloudContext(Map<String, Object?>? context) =>
    context?['state'] == 'inactive' &&
    context?['inactive_reason'] == 'cloud_unavailable';

/// Cheap selection for the recovery reader. This does not authorize status or
/// sending. The reader still verifies the entire retained writer scope.
Future<bool> mayRecoverRetainedCloudWriter(CommunityStore store) async =>
    _retainedCloudContext(await store.context()) &&
    await retainedReconfirmation(store) != null;

/// Only an already-authorized D422 writer paused by the legacy cloud writer
/// can use this read port. It never replays the original approval.
Future<CloudWriterRecovery?> recoverRetainedCloudWriter(
  CommunityStore store, {
  required CommunityAuthService auth,
  required bool Function() live,
}) async {
  const wait = (status: null, retry: true);
  const blocked = (status: null, retry: false);
  if (!_retainedCloudContext(await store.context())) return null;
  final record = await retainedReconfirmation(store);
  if (record == null) return null;
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final username = prefs.getString(AppPrefsKeys.standaloneUsername);
  if (username == null || !live()) return null;
  final personal = await CreationScopeRecord.canonicalizeOwnerDb(
    await LocalDbService.getDbPath(),
  );
  final reader = OwnerLegacyIntakeReader(personalDbPath: personal);
  Future<PostBindReapproval?> read() => PostBindReapproval.read(
    store: store,
    auth: auth,
    record: record,
    username: username,
    personal: personal,
    reader: reader,
    cloudRecovery: true,
  );
  final candidate = await read();
  if (candidate == null || !live()) return null;
  final evidence = AccessEvidence(store, prefs);
  var publishing = false;
  void recoveryDiagnostic(ReconfirmationReason reason) {
    RuntimeDiagnostics.reconfirmation(
      ReconfirmationStage.maintenanceStatus,
      reason,
    );
  }
  Future<bool> current() async =>
      live() &&
      await candidate.currentPrefs() &&
      (publishing ||
          prefs.getString(processingIdentityKey) == candidate.identityRaw) &&
      await auth.matchesReapprovalStorage(
        candidate.login.owner,
        candidate.storageDigest,
        checkPending: true,
      ) &&
      live();
  Future<void> applyDenial(String reason) async {
    if (!await current() || !await evidence.attemptCurrent(candidate.attempt)) {
      return;
    }
    await evidence.reject(
      reason,
      stillCurrent: live,
      currentSql: (tx) async {
        try {
          await candidate.checkSql(store, tx);
          return await current();
        } on AuthFenceWait {
          return false;
        }
      },
    );
  }

  try {
    final permission = await auth.readReconfirmationStatus(
      login: candidate.login,
      postBindApproval: candidate,
      binding: candidate.binding,
      current: current,
    );
    final status = permission.status;
    Future<bool> verified() async =>
        live() &&
        reconfirmationEvidenceIsFresh(
          age: status.age,
          expiresAt: permission.expiresAt,
          now: DateTime.now(),
        ) &&
        await permission.sessionCurrent() &&
        live();
    if (status.serverTime.difference(status.receivedAt).abs() >=
            communityGateFreshMaxAge ||
        !await verified()) {
      return wait;
    }

    return await LocalDbService.withStorageExchange(personal, () async {
      final observed = await read();
      if (observed == null ||
          !candidate.sameAttempt(observed) ||
          !await verified()) {
        return wait;
      }
      final binding = await AccessBinding.current(
        store,
        prefs,
        auth: auth,
        namespace: candidate.login.project,
        dbOwner: () => reader.readReconfirmationMember(personal),
      );
      if (binding == null ||
          binding.sessionOwnerId != candidate.login.owner ||
          binding.login != candidate.login.tag ||
          binding.database != candidate.attempt.database ||
          binding.context['connection_id'] != candidate.binding.connection ||
          binding.context['writer_epoch'] != candidate.binding.epoch) {
        return blocked;
      }
      // Keep a committed send barrier if prefs publication outlives a rolled
      // back SQLite transaction. The historical context timestamp is retained,
      // so that the same approved scope can retry without replaying approval.
      final attempt = await evidence.markStatusUnknown(
        candidate.attempt,
        stillCurrent: live,
      );
      if (attempt == null) return wait;
      final active = AccessBinding(
        namespace: binding.namespace,
        owner: binding.owner,
        confirmedSession: binding.confirmedSession,
        sessionOwnerId: binding.sessionOwnerId,
        memberKey: binding.memberKey,
        dataset: binding.dataset,
        local: binding.local,
        database: binding.database,
        login: binding.login,
        configuration: binding.configuration,
        context: {
          ...binding.context,
          'state': 'active',
          'inactive_reason': null,
        },
      );
      publishing = true;
      final saved = await evidence.confirm(
        active,
        attempt,
        status.receivedAt,
        current: () async =>
            await verified() &&
            await candidate.maintenanceFilesCurrent(reader) &&
            await verified(),
        uploadVerified: true,
        liveStatus: true,
        reconfirmationId: record.confirmationId,
        expectedMaintenanceIdentity: candidate.identityRaw,
        restoreCloudContext: true,
        verifySql: (tx) => candidate.checkSql(store, tx),
      );
      if (!saved ||
          !await verified() ||
          !await hasReconfirmedAccess(store, record, auth: auth) ||
          await evidence.valid(active, DateTime.now(), upload: true) == null) {
        return wait;
      }
      RuntimeDiagnostics.reconfirmation(
        ReconfirmationStage.maintenanceStatus,
        ReconfirmationReason.maintenanceMatch,
      );
      return (status: status, retry: false);
    });
  } on CommunityAccountError catch (error) {
    if (error.isAuth) await applyDenial('kakao_reauth_required');
    recoveryDiagnostic(error.serviceUnavailable
        ? ReconfirmationReason.maintenanceUnreadable
        : ReconfirmationReason.maintenanceMismatch);
    return error.serviceUnavailable ? wait : blocked;
  } on ReconfirmationStatusRejected catch (error) {
    final denial = error.confirmedDenial;
    if (denial != null) await applyDenial(denial);
    final unavailable = error.reason == ReconfirmationStatusFailure.unavailable;
    recoveryDiagnostic(unavailable
        ? ReconfirmationReason.maintenanceUnreadable
        : ReconfirmationReason.maintenanceMismatch);
    return unavailable ? wait : blocked;
  } on AuthFenceWait catch (error) {
    final busy = error is AuthStorageWait || error is AuthCapacityWait;
    recoveryDiagnostic(busy
        ? ReconfirmationReason.maintenanceUnreadable
        : ReconfirmationReason.maintenanceMismatch);
    return busy ? wait : blocked;
  } catch (error) {
    recoveryDiagnostic(ReconfirmationReason.maintenanceUnreadable);
    final kind = classifyDbFailure(error);
    if (kind == DbFailureKind.locked || kind == DbFailureKind.inUse) return wait;
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.channel,
      RuntimeDiagStage.error,
      code: 'sharing_recovery_blocked',
      error: error,
    );
    return blocked;
  }
}
