import '../community_wiring.dart';
import 'reconfirmation_execution.dart';
import 'dart:async';
import 'dart:io';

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
import '../gate/community_account_client.dart';
import '../gate/gate_state.dart' show communityGateFreshMaxAge;
import '../installation_identity_port.dart';
import '../sharing/sharing_status.dart';
import 'reconfirmation_record.dart';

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

final class ReconfirmationResult {
  const ReconfirmationResult(this.outcome, {this.retryAt});

  final ReconfirmationOutcome outcome;
  final DateTime? retryAt;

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

final class ReconfirmationCandidate {
  const ReconfirmationCandidate._({
    required this.local,
    required this.personal,
    required this.shared,
    required this.filesDigest,
    required this.installation,
    required this.sharedIdentity,
    required this.providerEpoch,
    required this.nativePin,
  });

  final ReconfirmationLocalSnapshot local;
  final String personal, shared, sharedIdentity, filesDigest, installation;
  final int providerEpoch;
  final String nativePin;

  String get maskedUsername {
    final chars = local.username.trim().runes;
    return chars.length < 3 ? '**' : '${String.fromCharCode(chars.first)}**';
  }

  bool _same(ReconfirmationCandidate other) =>
      filesDigest == other.filesDigest &&
      nativePin == other.nativePin &&
      providerEpoch == other.providerEpoch &&
      local.authRevision == other.local.authRevision &&
      local.credentialGeneration == other.local.credentialGeneration &&
      local.externalDigest == other.local.externalDigest &&
      local.loginDigest == other.local.loginDigest &&
      local.sql.digest == other.local.sql.digest;
}

/// Pre-bootstrap recovery. All work before the user's choice is local, and
/// the original fence continues to be an ordinary pending account change.
final class OfficialAccountReconfirmation {
  OfficialAccountReconfirmation({required this.provider, this.onRecorded});

  final ReportProvider provider;

  /// Unit 2 can join bootstrap using this durable, purpose-limited record.
  final Future<void> Function(ReconfirmationRecord)? onRecorded;
  final _reader = const OwnerLegacyIntakeReader();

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
    if (!Platform.isAndroid ||
        !_standalone ||
        provider.standaloneUsername.trim().isEmpty) {
      return null;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (!await SharingStatusService().mayQueryServer()) return null;
      final personal = await CreationScopeRecord.canonicalizeOwnerDb(
        await LocalDbService.getDbPath(),
      );
      final shared = await CreationScopeRecord.canonicalizeOwnerDb(
        p.join(await getDatabasesPath(), communityStoreFileName),
      );
      final retained = await readRetainedReconfirmation(shared);
      if (retained != null) {
        final scope = await ReconfirmationExecution.open(
          shared: shared,
          record: retained,
        );
        final local = await scope.validate(
          allowActive: true,
          requireFresh: false,
        );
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
        if (!observed._same(checked)) return null;
        final existing = checked.local.sql.approval;
        if (existing != null) {
          final record = ReconfirmationRecord.parse(existing);
          if (!_matchesRecord(record, checked) || !await record.verify()) {
            return null;
          }
        }
        return checked;
      });
    } catch (_) {
      // A failed local observation supplies no basis to offer confirmation.
      return null;
    }
  }

  bool _matchesRecord(ReconfirmationRecord record, ReconfirmationCandidate c) =>
      record.matchesFiles(
        installation: c.installation,
        filesDigest: c.filesDigest,
      ) &&
      record.subject['login'] == c.local.loginDigest &&
      (record.fields['baseline'] as Map)['external'] ==
          c.local.externalDigest &&
      (record.fields['baseline'] as Map)['sql'] == c.local.sql.digest;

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
    try {
      final status = await control.status();
      if (status['code'] != 'Recovering' || status['boundDbUuid'] != null) {
        throw const ReconfirmationLocalRejected(
          ReconfirmationLocalFailure.evidence,
        );
      }
    } on ControlV2NativeError catch (error) {
      if (error.code != 'BootstrapRequired') rethrow;
    }
    final observation = await control.observeRecovery();
    if (observation.state != ControlRecoveryState.recovering ||
        observation.phase != ControlRecoveryPhase.awaitingSource ||
        observation.nativeIntake?.version != 1 ||
        (alias != null &&
            controlV2Canonical(alias.original.toWire()) !=
                controlV2Canonical(observation.nativeIntake?.toWire()))) {
      throw const ReconfirmationLocalRejected(
        ReconfirmationLocalFailure.evidence,
      );
    }
    final local = await _reader.readReconfirmation(shared, personal, user);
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
  }) async {
    final record = await CreationScopeRecord.fileFor(shared);
    await PrivateFiles.ensureDirectory(record.parent);
    final hold = await PrivateFiles.holdExclusiveLock(
      creationScopeLockFile(record),
    );
    try {
      return await AuthSessionWriterLatch().run(
        () => DatabaseStorage.withExchange(personal, () async {
          Future<T> readProtected() async {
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
            return DatabaseStorage.withExchange(shared, readProtected);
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
        }),
      );
    } finally {
      await hold.release();
    }
  }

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
        candidate.local.username == provider.standaloneUsername &&
        credentials == StandaloneAuthService.credentialGeneration &&
        identical(auth, CommunityAuthService.configuredProvider) &&
        authEpoch == auth?.accountIdentityRevision;
    const changed = ReconfirmationResult(ReconfirmationOutcome.changed);
    if (auth == null || !live()) return changed;
    try {
      final existing = await readRetainedReconfirmation(candidate.shared);
      if (existing != null) {
        final scope = await ReconfirmationExecution.open(
          shared: candidate.shared,
          record: existing,
        );
        await scope.validate(allowActive: true, requireFresh: false);
        return live() ? await _continue(existing) : changed;
      }
      final initial = await _observe(candidate.personal, candidate.shared);
      if (!live() || !candidate._same(initial)) return changed;
      final official = await StandaloneAuthService.nativeCredentials();
      if (official == null || official.username != initial.local.username) {
        return const ReconfirmationResult(ReconfirmationOutcome.account);
      }
      await StandaloneApiService.verifyCurrentOfficialAccount(official);
      if (!live()) return changed;
      final direct = await DirectKakaoOwner.instance.authenticateCandidate(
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
        return const ReconfirmationResult(ReconfirmationOutcome.account);
      }
      await StandaloneAuthService.checkNativeScope(official);
      final beforeStatus = await _observe(candidate.personal, candidate.shared);
      if (!candidate._same(beforeStatus) || !live()) return changed;

      // No SQL transaction or personal/creation hold spans either HTTP call.
      // A short Cloud admission/settlement uses its own SQL transaction.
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
      if (!fresh()) return changed;
      final ReconfirmationRecord record = await _protected(
        candidate.personal,
        candidate.shared,
        (hold, alias) async {
          final observed = await _observe(
            candidate.personal,
            candidate.shared,
            alias: alias,
          );
          if (!fresh() ||
              !candidate._same(observed) ||
              !await permitted.sessionCurrent()) {
            throw const AuthFenceWait('reconfirmation_changed');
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
          final original = Map<String, Object?>.of(observed.local.sql.original)
            ..remove('history');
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
          if (!await approved.verify() ||
              !await permitted.sessionCurrent() ||
              !fresh()) {
            throw const AuthFenceWait('reconfirmation_changed');
          }
          await _commit(observed, approved, fresh);
          final after = await _observe(
            candidate.personal,
            candidate.shared,
            alias: alias,
          );
          if (!observed._same(after) ||
              after.local.sql.approval != approved.encoded ||
              !await permitted.sessionCurrent() ||
              !fresh()) {
            throw const AuthFenceWait('reconfirmation_changed');
          }
          await hold.verify();
          return approved;
        },
        exclusiveShared: true,
      );
      return live() ? await _continue(record) : changed;
    } catch (error) {
      if (isOfficialIosFailure(error)) rethrow;
      return ReconfirmationResult.fromFailure(error);
    }
  }

  Future<Database> _openExisting(ReconfirmationCandidate candidate) async {
    final file = File(candidate.shared);
    if (await DatabaseFiles.identity(file) != candidate.sharedIdentity) {
      throw const AuthFenceWait('reconfirmation_file_changed');
    }
    return openAppDatabase(
      candidate.shared,
      singleInstance: false,
      onConfigure: (_) async {
        if (await DatabaseFiles.identity(file) != candidate.sharedIdentity) {
          throw const AuthFenceWait('reconfirmation_file_changed');
        }
      },
    );
  }

  Future<T> _withCloud<T>(
    ReconfirmationCandidate candidate,
    CommunityAuthService auth,
    Future<T> Function(void Function(Future<Object?>)) body,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    if (!await SharingStatusService().mayQueryServer()) {
      throw const AuthFenceWait('reconfirmation_not_selected');
    }
    final db = await _openExisting(candidate);
    final cloud = CloudAvailability(
      CommunityStore.attached(db),
      auth.config.supabaseUrl,
    );
    final actual = <Future<void>>[];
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
      return await CloudAvailability.withExistingReadControl(
        cloud,
        () => body(
          (request) => actual.add(
            request.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
          ),
        ),
      );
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
      unawaited(close().catchError((Object _) {}));
    }
  }

  Future<void> _commit(
    ReconfirmationCandidate current,
    ReconfirmationRecord record,
    bool Function() fresh,
  ) async {
    final db = await _openExisting(current);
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
