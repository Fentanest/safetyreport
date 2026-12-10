import '../community_wiring.dart';
import 'reconfirmation_execution.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../../models/app_mode.dart';
import '../../providers/report_provider.dart';
import '../../services/community_auth_service.dart';
import '../../services/file_storage.dart';
import '../../services/local_db_service.dart';
import '../../services/local_owner/direct_kakao_owner.dart';
import '../../services/local_owner/local_owner_identity.dart';
import '../../services/official_ios_failure.dart';
import '../../services/runner_legacy_transfer_evidence.dart';
import '../../services/sqlite_connection.dart';
import '../../services/standalone_api_service.dart';
import '../../services/standalone_auth_service.dart';
import '../auth/auth_commit_fence.dart';
import '../auth/same_account_resolution.dart';
import '../auth/pending_account_change.dart' show officialChangeTargetDigest;
import '../auth/official_account_change_completion.dart';
import '../capture/server_completed.dart' show applyPreviousOfficialAccountDeletionIn;
import '../v3/normal_observation.dart' show normalContributor;
import '../../services/app_prefs_keys.dart';
import '../../services/official_account_change_display.dart';
import '../campaign/control/control_recovery_types.dart';
import '../campaign/control/control_v2_codec.dart';
import '../campaign/control/control_v2_transport.dart';
import '../campaign/control/d370_alias_evidence.dart';
import '../campaign/control/legacy_adoption.dart';
import '../campaign/control/legacy_adoption_intake.dart';
import '../campaign/control/ownership.dart';
import '../cloud_availability.dart';
import '../community_store.dart';
import '../creation_activation_port.dart' show creationScopeLockFile;
import '../creation_scope_record.dart';
import '../diagnostics/runtime_diagnostics.dart';
import '../gate/community_account_client.dart';
import '../gate/account_change_contract.dart';
import '../gate/gate_state.dart' show communityGateFreshMaxAge, datasetKeyForOfficialId;
import '../installation_identity_port.dart';
import '../sharing/sharing_assembly.dart' show sharingConsentEvidence, readStoredRevocationRevision, writeSharingRevocationIn;
import '../sharing/sharing_status.dart';
import '../sharing/first_share_confirmation.dart' show firstShareConfirmationKey;
import 'reconfirmation_record.dart';
import 'post_bind_reapproval.dart';
import '../gate/community_gate.dart' show ReconfirmationGate;

part 'pending_official_change_flow.dart';
part 'finish_official_account_change.dart';
part 'official_account_change_inquiry.dart';

enum ReconfirmationOutcome {
  saved,
  cancelled,
  account,
  pending,
  changed,
  device,
  consent,
  wait,
  evidence,
}

final class _Changed extends AuthFenceWait {
  const _Changed(this.reason) : super('reconfirmation_changed');
  final ReconfirmationReason reason;
}

final class ReconfirmationResult {
  const ReconfirmationResult(this.outcome, {this.retryAt, this.code});

  final ReconfirmationOutcome outcome;
  final DateTime? retryAt;
  final String? code;

  ReconfirmationResult report(ReconfirmationStage stage, {Object? error}) {
    if (outcome == ReconfirmationOutcome.saved ||
        outcome == ReconfirmationOutcome.cancelled) {
      return this;
    }
    final reason = switch (error) {
      ReconfirmationLocalRejected(diagnostic: final reason?) => reason,
      FormatException() => ReconfirmationReason.format,
      DatabaseStorageBusy() => ReconfirmationReason.storageBusy,
      PrivateFileHoldBusy() => ReconfirmationReason.holdBusy,
      _Changed(:final reason) => reason,
      AuthFenceWait(
        code: 'reconfirmation_scope_changed' ||
            'reconfirmation_changed' ||
            'reconfirmation_not_selected',
      ) =>
        ReconfirmationReason.scope,
      AuthFenceWait(code: 'reconfirmation_file_changed') =>
        ReconfirmationReason.files,
      AuthFenceWait(code: 'reconfirmation_session_changed') =>
        ReconfirmationReason.login,
      AuthFenceWait(
        code: 'reconfirmation_conflict' || 'reconfirmation_sql_changed',
      ) =>
        ReconfirmationReason.sql,
      LocalOwnerFailure(kind: LocalOwnerFailureKind.scopeChanged) =>
        ReconfirmationReason.scope,
      AuthFenceWait() => ReconfirmationReason.authFence,
      ReconfirmationStatusRejected(
        reason: ReconfirmationStatusFailure.unavailable,
      ) =>
        ReconfirmationReason.statusUnavailable,
      _ => switch (outcome) {
        ReconfirmationOutcome.account => ReconfirmationReason.account,
        ReconfirmationOutcome.pending => ReconfirmationReason.pending,
        ReconfirmationOutcome.changed => ReconfirmationReason.changed,
        ReconfirmationOutcome.device => ReconfirmationReason.device,
        ReconfirmationOutcome.consent => ReconfirmationReason.consent,
        ReconfirmationOutcome.evidence => ReconfirmationReason.evidence,
        _ => switch (stage) {
          ReconfirmationStage.confirmStatus ||
          ReconfirmationStage.refreshStatus =>
            ReconfirmationReason.statusUnavailable,
          ReconfirmationStage.confirmSeal => ReconfirmationReason.sealError,
          ReconfirmationStage.confirmContinue ||
          ReconfirmationStage.continuePreparation ||
          ReconfirmationStage.continueSharing =>
            ReconfirmationReason.continueWait,
          _ => ReconfirmationReason.wait,
        },
      },
    };
    RuntimeDiagnostics.reconfirmation(stage, reason);
    return ReconfirmationResult(outcome, retryAt: retryAt, code: reason.code);
  }

  static ReconfirmationResult fromFailure(Object error) {
    final outcome = switch (error) {
      ReconfirmationLocalRejected(:final reason) => switch (reason) {
        ReconfirmationLocalFailure.account => ReconfirmationOutcome.account,
        ReconfirmationLocalFailure.pending => ReconfirmationOutcome.pending,
        ReconfirmationLocalFailure.evidence => ReconfirmationOutcome.evidence,
      },
      ReconfirmationStatusRejected(:final reason) => switch (reason) {
        ReconfirmationStatusFailure.account => ReconfirmationOutcome.account,
        ReconfirmationStatusFailure.device => ReconfirmationOutcome.device,
        ReconfirmationStatusFailure.consent => ReconfirmationOutcome.consent,
        ReconfirmationStatusFailure.unavailable => ReconfirmationOutcome.wait,
      },
      CommunityAccountError(isAuth: true) ||
      SharingKakaoIdentityMismatch() ||
      OfficialSessionRejectedException() => ReconfirmationOutcome.account,
      AuthFenceWait() ||
      LocalOwnerFailure(
        kind: LocalOwnerFailureKind.scopeChanged,
      ) => ReconfirmationOutcome.changed,
      FormatException() => ReconfirmationOutcome.evidence,
      _ => ReconfirmationOutcome.wait,
    };
    final wait = error is CommunityAccountError
        ? error.retryAfterSeconds
        : null;
    return ReconfirmationResult(
      outcome,
      retryAt: wait == null
          ? null
          : DateTime.now().add(Duration(seconds: wait.ceil())),
    );
  }
}

/// 표시 전용 안전신문고 아이디 가림. 저장·대조·서버 전송에 쓰지 않는다.
/// trim 기준 글자(runes) 길이 2자 이하 `***`, 3~4자 앞 2글자+`***`,
/// 5자 이상 앞 3글자+`***`.
String maskOfficialUsername(String username) {
  final trimmed = username.trim();
  final length = trimmed.runes.length;
  if (length <= 2) return '***';
  final shown = String.fromCharCodes(
    trimmed.runes.take(length <= 4 ? 2 : 3),
  );
  return '$shown***';
}

final class ReconfirmationCandidate {
  const ReconfirmationCandidate._({
    required ReconfirmationLocalSnapshot local,
    required this.personal,
    required this.shared,
    required this.filesDigest,
    required this.installation,
    required this.sharedIdentity,
    required this.providerEpoch,
    required this.nativePin,
  }) : _local = local, _postBind = null;

  ReconfirmationCandidate._reapproval(
    PostBindReapproval reapproval,
    this.providerEpoch,
    this.sharedIdentity,
  ) : _postBind = reapproval,
      _local = null,
      personal = reapproval.personal,
      shared = reapproval.shared,
      filesDigest = reapproval.record.subject['files'] as String,
      installation = reapproval.record.subject['installation'] as String,
      nativePin = reapproval.record.subject['native_pin'] as String;

  final ReconfirmationLocalSnapshot? _local;
  ReconfirmationLocalSnapshot get local => _local!;
  final PostBindReapproval? _postBind;
  bool get isPostBindReapproval => _postBind != null;
  String get _username => _postBind?.username ?? local.username;

  final String personal, shared, sharedIdentity, filesDigest, installation;
  final int providerEpoch;
  final String nativePin;

  String get maskedUsername => maskOfficialUsername(_username);

  ReconfirmationReason? _difference(
    ReconfirmationCandidate other, {
    bool selected = false,
  }) {
    if (filesDigest != other.filesDigest) return ReconfirmationReason.files;
    if (nativePin != other.nativePin || providerEpoch != other.providerEpoch) {
      return ReconfirmationReason.scope;
    }
    if (local.authRevision != other.local.authRevision ||
        local.credentialGeneration != other.local.credentialGeneration ||
        local.loginDigest != other.local.loginDigest) {
      return ReconfirmationReason.login;
    }
    if ((selected ? local.selectedExternalDigest : local.externalDigest) !=
        other.local.externalDigest) {
      return ReconfirmationReason.external;
    }
    if (local.sql.digest != other.local.sql.digest) {
      return ReconfirmationReason.sql;
    }
    return null;
  }
}

/// Pre-bootstrap recovery. All work before the user's choice is local, and
/// the original fence continues to be an ordinary pending account change.
final class OfficialAccountReconfirmation {
  OfficialAccountReconfirmation({required this.provider, this.onRecorded})
    : _reader = const OwnerLegacyIntakeReader(),
      _isAndroid = Platform.isAndroid,
      _scopeRoot = null,
      _directOwner = DirectKakaoOwner.instance;

  @visibleForTesting
  OfficialAccountReconfirmation.forAndroidHost({
    required this.provider,
    required OwnerLegacyIntakeReader reader,
    required DirectKakaoOwner directOwner,
    required String scopeRoot,
    this.onRecorded,
  }) : _reader = reader,
       _isAndroid = true,
       _scopeRoot = scopeRoot,
       _directOwner = directOwner;

  final ReportProvider provider;

  /// Unit 2 can join bootstrap using this durable, purpose-limited record.
  final Future<void> Function(ReconfirmationRecord)? onRecorded;
  final OwnerLegacyIntakeReader _reader;
  final bool _isAndroid;
  final String? _scopeRoot;
  final DirectKakaoOwner _directOwner;

  // The map, settings and setup route can each create a service in the
  // foreground isolate. Use one admission gate for all of them.
  static Future<void>? _confirming;
  static ({Object scope, Future<ReconfirmationCandidate?> result})?
  _readingCandidate;

  SharingStatusService _sharing(String personal, String shared) =>
      SharingStatusService(
        priorConsentEvidence: () async {
          final auth = CommunityAuthService.configuredProvider;
          if (auth == null) return false;
          final db = await openAppDatabase(
            shared,
            readOnly: true,
            singleInstance: false,
          );
          try {
            return await sharingConsentEvidence(
              store: CommunityStore.attached(db),
              dbOwner: () => _reader.readReconfirmationMember(personal),
              sessionFingerprint: auth.sessionFingerprint,
            );
          } finally {
            await db.close();
          }
        },
      );

  Future<ReconfirmationResult> _continue(ReconfirmationRecord record) async {
    final callback = onRecorded;
    if (callback != null) {
      await callback(record);
      return const ReconfirmationResult(ReconfirmationOutcome.saved);
    }
    final gate = CommunityWiring.gate;
    return gate == null
        ? const ReconfirmationResult(ReconfirmationOutcome.wait)
        : gate.continueReconfirmation(record);
  }

  bool get _standalone =>
      provider.appMode == AppMode.standalone && !provider.isStandaloneDemo;

  Future<ReconfirmationCandidate?> candidate() async {
    if (!_isAndroid) return null;
    while (true) {
      final confirmation = _confirming;
      if (confirmation != null) {
        // Confirmation can change the session or sharing state. Take a
        // fresh scope snapshot once it has finished.
        await confirmation;
        continue;
      }
      final user = provider.standaloneUsername;
      if (!_standalone || user.trim().isEmpty) return null;

      final epoch = provider.accountConfigEpoch;
      final credentials = StandaloneAuthService.credentialGeneration;
      final auth = CommunityAuthService.configuredProvider;
      final authEpoch = auth?.accountIdentityRevision;
      bool live() =>
          _standalone &&
          provider.accountConfigEpoch == epoch &&
          provider.standaloneUsername == user &&
          StandaloneAuthService.credentialGeneration == credentials &&
          identical(CommunityAuthService.configuredProvider, auth) &&
          auth?.accountIdentityRevision == authEpoch;
      final scope = (
        provider,
        epoch,
        user,
        credentials,
        auth,
        authEpoch,
        _scopeRoot,
      );
      final reading = _readingCandidate;
      if (reading != null) {
        final candidate = await reading.result;
        if (reading.scope == scope) return live() ? candidate : null;
        continue;
      }
      final result = _readCandidateIfCurrent(live);
      _readingCandidate = (scope: scope, result: result);
      try {
        return await result;
      } finally {
        _readingCandidate = null;
      }
    }
  }

  Future<ReconfirmationCandidate?> _readCandidateIfCurrent(
    bool Function() live,
  ) async {
    try {
      final found = await _retryStorage(live, _readCandidate);
      return live() ? found : null;
    } catch (_) {
      // A failed local observation supplies no basis to offer confirmation.
      return null;
    }
  }

  Future<ReconfirmationCandidate?> _readCandidate() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final personal = await CreationScopeRecord.canonicalizeOwnerDb(
      _reader.personalDbPath ?? await LocalDbService.getDbPath(),
    );
    final shared = await CreationScopeRecord.canonicalizeOwnerDb(
      p.join(await getDatabasesPath(), communityStoreFileName),
    );
    if (!await _sharing(personal, shared).mayQueryServer()) return null;
    final retained = await readRetainedReconfirmation(shared);
    if (retained != null) {
      final scope = await ReconfirmationExecution.open(
        shared: shared,
        record: retained,
        reader: _reader,
        scopeRoot: _scopeRoot,
      );
      final ReconfirmationLocalSnapshot local;
      try {
        local = await scope.validate(allowActive: true, requireFresh: false);
      } catch (error) {
        if (error is! ReconfirmationLocalRejected &&
            (error is! AuthFenceWait || error.code != 'reconfirmation_changed')) {
          rethrow;
        }
        final gate = CommunityWiring.gate;
        if (await gate?.hasRetainedWriterReconnect(shared, retained) == true) {
          return null;
        }
        final candidate = await gate?.readPostBindReapproval(
          shared: shared, personal: personal, username: provider.standaloneUsername,
          reader: _reader, record: retained,
        );
        return candidate == null ? null : ReconfirmationCandidate._reapproval(
          candidate, provider.accountConfigEpoch, scope.sharedIdentity,
        );
      }
      if (local.username != provider.standaloneUsername || !_standalone) {
        return null;
      }
      return ReconfirmationCandidate._(
        local: local,
        personal: personal,
        shared: shared,
        filesDigest: retained.subject['files'] as String,
        installation: retained.subject['installation'] as String,
        nativePin: retained.subject['native_pin'] as String,
        sharedIdentity: scope.sharedIdentity,
        providerEpoch: provider.accountConfigEpoch,
      );
    }
    // Check eligibility before taking an exchange hold. A normal phone
    // never needs to drain its personal handle for this card.
    final observed = await _observe(personal, shared);
    return await _protected(personal, shared, (hold, alias) async {
      final checked = await _observe(personal, shared, alias: alias);
      await hold.verify();
      if (observed._difference(checked) != null) return null;
      final existing = checked.local.sql.approval;
      if (existing != null) {
        final record = ReconfirmationRecord.parse(existing);
        if (!_matchesRecord(record, checked) || !await record.verify()) {
          return null;
        }
      }
      return checked;
    });
  }

  bool _matchesRecord(ReconfirmationRecord record, ReconfirmationCandidate c) =>
      record.matchesFiles(
        installation: c.installation,
        filesDigest: c.filesDigest,
      ) &&
      record.matchesSnapshot(
        login: c.local.loginDigest,
        external: c.local.externalDigest,
        sql: c.local.sql.digest,
        legacySql: c.local.sql.legacyDigest,
        previousSql: c.local.sql.previousDigest,
        previousNoticeSql: c.local.sql.previousNoticeDigest,
        previousExternal: c.local.previousExternalDigest,
        legacyExternal: c.local.legacyExternalDigest,
      );

  Future<ReconfirmationCandidate> _observe(
    String personal,
    String shared, {
    D370AliasProposal? alias,
  }) async {
    final epoch = provider.accountConfigEpoch;
    final user = provider.standaloneUsername;
    if (!_standalone || user.trim().isEmpty) {
      throw const ReconfirmationLocalRejected(
        ReconfirmationLocalFailure.account,
      );
    }
    final identity = await DatabaseFiles.identity(File(shared));
    final transfer = await const MainProcessTransferEvidence().read(shared);
    if (transfer.judgment != LegacyTransferJudgment.notTransferred ||
        transfer.quarantine is! NoQuarantineManifest) {
      throw const ReconfirmationLocalRejected(
        ReconfirmationLocalFailure.evidence,
      );
    }
    final install = await InstallationIdentityPort.inspectExisting();
    final pin = await reconfirmationChannel.invokeMethod<String>(
      'readReconfirmationOriginPin',
    );
    if (install is! InstallationIdentityPresent ||
        !reconfirmationMatch(reconfirmationHash, pin)) {
      throw const ReconfirmationLocalRejected(
        ReconfirmationLocalFailure.evidence,
      );
    }
    final control = OwnershipBroker.engine.controlTransport();
    var opened = false;
    try {
      final status = await control.status();
      if (status['code'] != 'Recovering' || status['boundDbUuid'] != null) {
        throw const ReconfirmationLocalRejected(
          ReconfirmationLocalFailure.evidence,
        );
      }
      opened = true;
    } on ControlV2NativeError catch (error) {
      if (error.code != 'BootstrapRequired') rethrow;
    }
    final observation = await control.observeRecovery();
    final awaitingSource =
        observation.state == ControlRecoveryState.recovering &&
        observation.phase == ControlRecoveryPhase.awaitingSource;
    final liveUnbound =
        opened &&
        observation.state == ControlRecoveryState.idle &&
        observation.phase == ControlRecoveryPhase.none;
    final intake = observation.nativeIntake;
    final reads = intake?.reads;
    if ((!awaitingSource && !liveUnbound) ||
        intake?.version != 1 ||
        reads?['activationTrace'] != RecoveryIntakeReadStatus.malformed ||
        reads?['nativeValidControlRow'] != RecoveryIntakeReadStatus.absent ||
        reads?['creatorReceipt'] != RecoveryIntakeReadStatus.absent ||
        reads?['currentGenerationTrace'] != RecoveryIntakeReadStatus.absent ||
        (alias != null &&
            controlV2Canonical(alias.original.toWire()) !=
                controlV2Canonical(intake?.toWire()))) {
      throw const ReconfirmationLocalRejected(
        ReconfirmationLocalFailure.evidence,
      );
    }
    // A same-session refresh holds this latch through secure storage and its
    // SQL lease. Observe the settled pair, including on return from Kakao.
    // The final exchange already owns the latch and re-enters it here.
    final local = await AuthSessionWriterLatch().run(
      () => _reader.readReconfirmation(shared, personal, user),
    );
    if (epoch != provider.accountConfigEpoch ||
        !_standalone ||
        user != provider.standaloneUsername ||
        identity != await DatabaseFiles.identity(File(shared))) {
      throw const ReconfirmationLocalRejected(
        ReconfirmationLocalFailure.account,
      );
    }
    return ReconfirmationCandidate._(
      local: local,
      personal: personal,
      shared: shared,
      installation: install.installId,
      nativePin: pin!,
      sharedIdentity: identity,
      providerEpoch: epoch,
      filesDigest: reconfirmationFilesDigest(
        install.installId,
        personal,
        local.personalIdentity,
        shared,
        identity,
      ),
    );
  }

  Future<T> _protected<T>(
    String personal,
    String shared,
    Future<T> Function(PrivateFileHold, D370AliasProposal) body, {
    bool exclusiveShared = false,
    void Function()? beforeProtected,
  }) async {
    // 교환 잠금(holdExclusiveLock·AuthSessionWriterLatch)을 잡기 전에 진행 중인
    // DB 열기만 끝날 때까지 기다린다. 잠금 안에서 기다리지 않아 교착이 없고,
    // 지도 탭 진입 때 동시 DB 열기가 2.5초 재시도 예산을 소모해 카드를 숨기는
    // 경합을 막는다(이슈 183).
    if (LocalDbService.openingInProgress) {
      await LocalDbService.waitForPendingOpen();
    }
    final record = await CreationScopeRecord.fileFor(
      shared,
      scopeRoot: _scopeRoot,
    );
    await PrivateFiles.ensureDirectory(record.parent);
    final hold = await PrivateFiles.holdExclusiveLock(
      creationScopeLockFile(record),
    );
    try {
      return await AuthSessionWriterLatch().run(
        () => LocalDbService.withStorageExchange(personal, () async {
          Future<T> readProtected() async {
            beforeProtected?.call();
            final alias = await OwnershipBroker.engine
                .controlTransport()
                .proposeD370Alias(p.basename(personal));
            if (alias is! D370AliasProposal ||
                await CreationScopeRecord.slotExists(record)) {
              throw const ReconfirmationLocalRejected(
                ReconfirmationLocalFailure.evidence,
              );
            }
            return body(hold, alias);
          }

          if (exclusiveShared) {
            return CommunityStore.withFileExchange(
              shared,
              readProtected,
              waitForDrain: false,
            );
          }
          final family = await openAppDatabase(
            shared,
            readOnly: true,
            singleInstance: false,
          );
          try {
            return await readProtected();
          } finally {
            await family.close();
          }
        }, waitForDrain: false),
      );
    } finally {
      await hold.release();
    }
  }

  // Retry outside the creation lock, auth latch and DB exchange. The body may
  // already have changed prefs or committed SQL, so only retry admission.
  Future<T> _retryStorage<T>(
    FutureOr<bool> Function() current,
    Future<T> Function() attempt, {
    Duration budget = const Duration(milliseconds: 2500),
    bool Function()? entered,
  }) async {
    final clock = Stopwatch()..start();
    var delay = const Duration(milliseconds: 50);
    var openWaits = 0;
    while (true) {
      if (!await current()) throw const AuthFenceWait('reconfirmation_changed');
      try {
        return await attempt();
      } catch (error) {
        if (error is! DatabaseStorageBusy && error is! PrivateFileHoldBusy) {
          rethrow;
        }
        if (entered?.call() == true) rethrow;
        if (!await current()) {
          throw const AuthFenceWait('reconfirmation_changed');
        }
        // 잠금 취득 직후의 짧은 틈에 새 DB 열기가 시작돼 거절된 경우:
        // 다른 교환 경합 예산(2.5초)과 구분해 열기 완료 신호를 기다린 뒤 다시 시도한다(이슈 183).
        final isPendingOpen =
            error is DatabaseStorageBusy &&
            error.detail?['reason'] == LocalDbService.pendingOpenBusyReason;
        if (isPendingOpen && openWaits < 3) {
          openWaits++;
          clock.stop();
          try {
            await LocalDbService.waitForPendingOpen();
          } finally {
            clock.start();
          }
          continue;
        }
        if (clock.elapsed + delay >= budget) rethrow;
      }
      await Future<void>.delayed(delay);
      if (delay.inMilliseconds < 150) {
        delay += const Duration(milliseconds: 50);
      }
    }
  }

  /// 시험 전용: 재확인 후보 조회의 저장소 재시도 경로를 부하 없이 검증한다(이슈 183).
  @visibleForTesting
  Future<T> retryStorageForTest<T>(
    FutureOr<bool> Function() current,
    Future<T> Function() attempt, {
    Duration budget = const Duration(milliseconds: 2500),
    bool Function()? entered,
  }) => _retryStorage(current, attempt, budget: budget, entered: entered);

  Future<ReconfirmationResult> confirm(
    ReconfirmationCandidate candidate, {
    required bool Function() current,
    required Future<KakaoLoginMethod?> Function(bool) chooseMethod,
  }) async {
    final confirmedAt = DateTime.now().toUtc();
    final confirmation = newUuidV4();
    final credentials = StandaloneAuthService.credentialGeneration;
    final auth = CommunityAuthService.configuredProvider;
    final authEpoch = auth?.accountIdentityRevision;
    bool live() =>
        current() &&
        _standalone &&
        candidate.providerEpoch == provider.accountConfigEpoch &&
        candidate._username == provider.standaloneUsername &&
        credentials == StandaloneAuthService.credentialGeneration &&
        identical(auth, CommunityAuthService.configuredProvider) &&
        authEpoch == auth?.accountIdentityRevision;
    const changed = ReconfirmationResult(ReconfirmationOutcome.changed);
    var stage = ReconfirmationStage.confirmLocal;
    ReconfirmationResult changedLive() =>
        changed.report(stage, error: const _Changed(ReconfirmationReason.live));
    if (auth == null || !live()) return changedLive();
    if (_confirming != null) {
      return const ReconfirmationResult(
        ReconfirmationOutcome.wait,
      ).report(stage);
    }
    final confirmationDone = Completer<void>();
    _confirming = confirmationDone.future;
    try {
      // An already admitted read may be inside native code. Let it release
      // its holds before starting this confirmation.
      await _readingCandidate?.result;
      if (!live()) return changedLive();
      if (candidate._postBind case final reapproval?) {
        final gate = CommunityWiring.gate;
        if (gate == null || !live()) return changedLive();
        return await gate.refreshPostBindReapprovedWriter(
          reapproval, attemptId: confirmation, reader: _reader,
          currentView: () => live() && identical(CommunityWiring.gate, gate),
        );
      }
      final existing = await readRetainedReconfirmation(candidate.shared);
      if (existing != null) {
        final scope = await ReconfirmationExecution.open(
          shared: candidate.shared,
          record: existing,
          reader: _reader,
          scopeRoot: _scopeRoot,
        );
        await scope.validate(allowActive: true, requireFresh: false);
        stage = ReconfirmationStage.confirmContinue;
        if (!live()) return changedLive();
        return (await _continue(existing)).report(stage);
      }
      Future<ReconfirmationCandidate> observeIdle() => _retryStorage(
        live,
        () => _observe(candidate.personal, candidate.shared),
      );
      final initial = await observeIdle();
      if (!live()) return changedLive();
      if (candidate._difference(initial) case final difference?) {
        throw _Changed(difference);
      }
      stage = ReconfirmationStage.confirmOfficial;
      final official = await StandaloneAuthService.nativeCredentials();
      if (official == null || official.username != initial.local.username) {
        return const ReconfirmationResult(
          ReconfirmationOutcome.account,
        ).report(stage);
      }
      await StandaloneApiService.verifyCurrentOfficialAccount(official);
      if (!live()) return changedLive();
      stage = ReconfirmationStage.confirmKakao;
      final direct = await _directOwner.authenticateCandidate(
        chooseMethod: chooseMethod,
        current: live,
        databaseScope: () async =>
            await DatabaseFiles.identity(File(candidate.personal)),
      );
      if (direct == null) {
        return const ReconfirmationResult(ReconfirmationOutcome.cancelled);
      }
      if (direct.credential.memberId != initial.local.login.member ||
          !await direct.isCurrent()) {
        return const ReconfirmationResult(
          ReconfirmationOutcome.account,
        ).report(stage);
      }
      await StandaloneAuthService.checkNativeScope(official);
      final beforeStatus = await observeIdle();
      if (!live()) return changedLive();
      if (candidate._difference(beforeStatus) case final difference?) {
        throw _Changed(difference);
      }

      // No SQL transaction or personal/creation hold spans either HTTP call.
      // A short Cloud admission/settlement uses its own SQL transaction.
      stage = ReconfirmationStage.confirmStatus;
      final permitted = await _withCloud(candidate, auth, (onActual) async {
        return auth.readReconfirmationStatus(
          login: beforeStatus.local.login,
          direct: direct,
          binding: beforeStatus.local.sql.binding,
          current: () async => live(),
          onActualRequest: onActual,
        );
      });

      bool fresh() =>
          live() &&
          reconfirmationEvidenceIsFresh(
            age: permitted.status.age,
            expiresAt: permitted.expiresAt,
            now: DateTime.now(),
          );
      Future<bool> currentProof() async {
        if (!live()) throw const _Changed(ReconfirmationReason.live);
        if (!fresh()) throw const _Changed(ReconfirmationReason.freshness);
        if (!await permitted.sessionCurrent()) {
          throw const _Changed(ReconfirmationReason.login);
        }
        if (!live()) throw const _Changed(ReconfirmationReason.live);
        if (!fresh()) throw const _Changed(ReconfirmationReason.freshness);
        return true;
      }

      stage = ReconfirmationStage.confirmExchange;
      var entered = false;
      final record = await _retryStorage(
        currentProof,
        () => _protected(
          candidate.personal,
          candidate.shared,
          (hold, alias) async {
            stage = ReconfirmationStage.confirmEvidence;
            var observed = await _observe(
              candidate.personal,
              candidate.shared,
              alias: alias,
            );
            await currentProof();
            if (candidate._difference(observed) case final difference?) {
              throw _Changed(difference);
            }
            final status = permitted.status;
            if (status.serverTime.isBefore(
                  status.receivedAt.subtract(communityGateFreshMaxAge),
                ) ||
                status.serverTime.isAfter(
                  status.receivedAt.add(communityGateFreshMaxAge),
                )) {
              throw const ReconfirmationStatusRejected(
                ReconfirmationStatusFailure.unavailable,
              );
            }
            // Persist only the user's explicit choice, after both accounts and
            // the existing writer have been confirmed. Pin that one prefs
            // change before sealing and reject any unrelated concurrent change.
            final beforeSelection = observed;
            if (!beforeSelection.local.sharingSelected) {
              await _sharing(
                candidate.personal,
                candidate.shared,
              ).markSharingSelected();
              observed = await _observe(
                candidate.personal,
                candidate.shared,
                alias: alias,
              );
              if (!observed.local.sharingSelected) {
                throw const _Changed(ReconfirmationReason.external);
              }
              if (beforeSelection._difference(observed, selected: true)
                  case final difference?) {
                throw _Changed(difference);
              }
              await currentProof();
            }
            final original = Map<String, Object?>.of(
              observed.local.sql.original,
            )..remove('history');
            stage = ReconfirmationStage.confirmSeal;
            final approved = await ReconfirmationRecord.seal({
              'v': 1,
              'purpose': reconfirmationKey,
              'confirmation_id': confirmation,
              'action': 'keep_current_connection',
              'confirmed_at': confirmedAt.toIso8601String(),
              'original': original,
              'subject': {
                ...observed.local.sql.subject,
                'installation': observed.installation,
                'native_pin': observed.nativePin,
                'files': observed.filesDigest,
                'personal': reconfirmationDigest('personal', [
                  observed.local.personalIdentity,
                  observed.local.externalDigest,
                ]),
                'login': observed.local.loginDigest,
              },
              'baseline': {
                'external': observed.local.externalDigest,
                'sql': observed.local.sql.digest,
                'denial_reason': observed.local.sql.denialReason,
              },
              'server': {
                'origin': reconfirmationDigest('origin', status.origin),
                'connection': reconfirmationDigest(
                  'connection',
                  status.connection,
                ),
                'permissions': status.digest,
                'server_time': status.serverTime.toIso8601String(),
                'received_at': status.receivedAt.toIso8601String(),
                'session': observed.local.loginDigest,
              },
            });
            await hold.verify();
            if (!await approved.verify()) {
              throw const _Changed(ReconfirmationReason.scope);
            }
            await currentProof();
            stage = ReconfirmationStage.confirmCommit;
            await _commit(observed, approved, fresh);
            final after = await _observe(
              candidate.personal,
              candidate.shared,
              alias: alias,
            );
            if (observed._difference(after) case final difference?) {
              throw _Changed(difference);
            }
            if (after.local.sql.approval != approved.encoded) {
              throw const _Changed(ReconfirmationReason.sql);
            }
            await currentProof();
            await hold.verify();
            return approved;
          },
          exclusiveShared: true,
          beforeProtected: () {
            entered = true;
            if (!live()) throw const _Changed(ReconfirmationReason.live);
            if (!fresh()) throw const _Changed(ReconfirmationReason.freshness);
          },
        ),
        budget: const Duration(seconds: 10),
        entered: () => entered,
      );
      stage = ReconfirmationStage.confirmContinue;
      if (!live()) return changedLive();
      return (await _continue(record)).report(stage);
    } catch (error) {
      if (isOfficialIosFailure(error)) rethrow;
      return ReconfirmationResult.fromFailure(
        error,
      ).report(stage, error: error);
    } finally {
      _confirming = null;
      confirmationDone.complete();
    }
  }

  Future<Database> _openExisting(String shared, String identity) async {
    final file = File(shared);
    if (await DatabaseFiles.identity(file) != identity) {
      throw const AuthFenceWait('reconfirmation_file_changed');
    }
    return openAppDatabase(
      shared,
      singleInstance: false,
      onConfigure: (_) async {
        if (await DatabaseFiles.identity(file) != identity) {
          throw const AuthFenceWait('reconfirmation_file_changed');
        }
      },
    );
  }

  Future<T> _withCloud<T>(
    ReconfirmationCandidate candidate,
    CommunityAuthService auth,
    Future<T> Function(void Function(Future<Object?>)) body,
  ) => _withExistingCloud(
    candidate.personal, candidate.shared, candidate.sharedIdentity, auth, body,
  );

  Future<T> _withExistingCloud<T>(
    String personal, String shared, String identity, CommunityAuthService auth,
    Future<T> Function(void Function(Future<Object?>)) body,
  ) async {
    if (!await _sharing(personal, shared).mayQueryServer()) {
      throw const AuthFenceWait('reconfirmation_not_selected');
    }
    final db = await _openExisting(shared, identity);
    final cloud = CloudAvailability(
      CommunityStore.attached(db),
      auth.config.supabaseUrl,
    );
    final actual = <Future<void>>[];
    var pending = 0;
    var completed = false;
    try {
      final deadline = await cloud.deadline();
      if (deadline != null && deadline.isAfter(DateTime.now())) {
        throw CommunityAccountError(
          code: 'cloud_cooldown',
          message: '',
          retryAfterSeconds:
              deadline.difference(DateTime.now()).inMilliseconds / 1000,
        );
      }
      final result = await CloudAvailability.withExistingReadControl(
        cloud,
        () => body((request) {
          pending++;
          actual.add(
            request.then<void>(
              (_) {
                pending--;
              },
              onError: (Object _, StackTrace _) {
                pending--;
              },
            ),
          );
        }),
      );
      completed = true;
      return result;
    } finally {
      // Close after actual transport settlement, including a late response
      // to a request whose timed view already failed.
      Future<void> close() async {
        await Future.wait(actual);
        cloud.dispose();
        await db.close();
      }

      // The regular completion already settled. Keep only timed-out requests
      // alive long enough to relinquish their exact probe lease.
      if (!completed && pending != 0) {
        unawaited(close().catchError((Object _) {}));
      } else {
        await close();
      }
    }
  }

  Future<void> _commit(
    ReconfirmationCandidate current,
    ReconfirmationRecord record,
    bool Function() fresh,
  ) async {
    final db = await _openExisting(current.shared, current.sharedIdentity);
    try {
      await db.transaction(
        (tx) => _reader.recordReconfirmationInTransaction(
          tx,
          baseline: current.local,
          record: record,
          fresh: fresh,
        ),
        exclusive: true,
      );
    } finally {
      await db.close();
    }
  }
}
