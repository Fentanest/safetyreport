part of 'official_account_reconfirmation.dart';

/// The response and local observations travel together. Each later
/// confirmation must re-observe this source before it can consume the verdict.
final class PendingOfficialChangeReview {
  const PendingOfficialChangeReview._(
    this.source,
    this.result,
    this.operationId,
    this._candidate,
  );

  final PendingAccountChangeIntake source;
  final AccountChangeCheck result;
  final String operationId;
  final _PendingOfficialChangeCandidate _candidate;

  bool get isCurrent => _candidate.current();
}

final class _PendingOfficialChangeCandidate {
  const _PendingOfficialChangeCandidate({
    required this.username,
    required this.personal,
    required this.shared,
    required this.installation,
    required this.pin,
    required this.intake,
    required this.current,
  });

  final String username, personal, shared, installation, pin;
  final PendingAccountChangeIntake intake;
  final bool Function() current;

  Future<bool> filesCurrent() async =>
      current() &&
      await DatabaseFiles.identity(File(personal)) == intake.personalIdentity &&
      await DatabaseFiles.identity(File(shared)) == intake.sharedIdentity &&
      current();

  bool matches(_PendingOfficialChangeCandidate other) =>
      personal == other.personal &&
      shared == other.shared &&
      installation == other.installation &&
      pin == other.pin &&
      intake.snapshotDigest == other.intake.snapshotDigest;
}

extension PendingOfficialAccountChangeFlow on OfficialAccountReconfirmation {
  /// The setup lookup is explicit. A valid retained approval or a valid D422
  /// keep candidate belongs to its original flow.
  Future<PendingAccountChangeIntake?> pendingOfficialChange() async =>
      (await _pendingOfficialCandidate())?.intake;

  Future<_PendingOfficialChangeCandidate?> _pendingOfficialCandidate() async {
    final gate = CommunityWiring.gate;
    final auth = CommunityAuthService.configuredProvider;
    if (!_isAndroid ||
        !_standalone ||
        gate == null ||
        !gate.mayReviewPendingOfficialChange ||
        auth == null) {
      return null;
    }
    final username = provider.standaloneUsername;
    final epoch = provider.accountConfigEpoch;
    final credentials = StandaloneAuthService.credentialGeneration;
    final authEpoch = auth.accountIdentityRevision;
    bool current() =>
        _standalone &&
        gate.mayReviewPendingOfficialChange &&
        identical(gate, CommunityWiring.gate) &&
        identical(auth, CommunityAuthService.configuredProvider) &&
        epoch == provider.accountConfigEpoch &&
        credentials == StandaloneAuthService.credentialGeneration &&
        username == provider.standaloneUsername &&
        authEpoch == auth.accountIdentityRevision;

    final personal = await CreationScopeRecord.canonicalizeOwnerDb(
      _reader.personalDbPath ?? await LocalDbService.getDbPath(),
    );
    final shared = await CreationScopeRecord.canonicalizeOwnerDb(
      p.join(await getDatabasesPath(), communityStoreFileName),
    );
    final intake = await AuthSessionWriterLatch().run(
      () => _reader.readPendingAccountChange(
        shared: shared,
        personalPath: personal,
        username: username,
        auth: auth,
      ),
    );
    if (intake == null) return null;
    const invalid = PendingAccountChangeRejected(
      PendingAccountChangeFailure.invalid,
    );
    const unavailable = PendingAccountChangeRejected(
      PendingAccountChangeFailure.unavailable,
    );
    if (!current()) throw unavailable;
    final transfer = await const MainProcessTransferEvidence().read(shared);
    final install = await InstallationIdentityPort.inspectExisting();
    if (transfer.judgment != LegacyTransferJudgment.notTransferred ||
        transfer.quarantine is! NoQuarantineManifest ||
        install is! InstallationIdentityPresent) {
      throw invalid;
    }
    final control = OwnershipBroker.engine.controlTransport();
    final String pin;
    if (intake.database == null) {
      final observation = await control.observeRecovery();
      final unbound =
          observation.state == ControlRecoveryState.idle &&
          observation.phase == ControlRecoveryPhase.none;
      final awaiting =
          observation.state == ControlRecoveryState.recovering &&
          observation.phase == ControlRecoveryPhase.awaitingSource;
      final native = observation.nativeIntake;
      if ((!unbound && !awaiting) ||
          native?.version != 1 ||
          native?.reads['activationTrace'] !=
              RecoveryIntakeReadStatus.malformed ||
          native!.reads.entries.any(
            (entry) =>
                entry.key != 'activationTrace' &&
                entry.value != RecoveryIntakeReadStatus.absent,
          )) {
        throw invalid;
      }
      final observedPin = await reconfirmationChannel.invokeMethod<String>(
        'readReconfirmationOriginPin',
      );
      if (!reconfirmationMatch(reconfirmationHash, observedPin)) throw invalid;
      pin = observedPin!;
    } else {
      final status = await control.status();
      if (status['code'] != 'Ready' ||
          status['boundDbUuid'] != intake.database) {
        throw invalid;
      }
      pin = reconfirmationDigest('account_change_bound_store', [
        install.installId,
        intake.database,
        shared,
        intake.sharedIdentity,
      ]);
    }
    if (!await _sharing(personal, shared).mayQueryServer() || !current()) {
      throw unavailable;
    }
    return _PendingOfficialChangeCandidate(
      username: username,
      personal: personal,
      shared: shared,
      installation: install.installId,
      pin: pin,
      intake: intake,
      current: current,
    );
  }

  Future<PendingOfficialChangeReview?> checkPendingOfficialChange({
    required bool Function() viewCurrent,
    required Future<KakaoLoginMethod?> Function(bool) chooseMethod,
    String? operationId,
  }) async {
    const changed = PendingAccountChangeRejected(
      PendingAccountChangeFailure.unavailable,
    );
    const invalid = PendingAccountChangeRejected(
      PendingAccountChangeFailure.invalid,
    );
    if (!viewCurrent() || OfficialAccountReconfirmation._confirming != null) {
      throw changed;
    }
    final done = Completer<void>();
    OfficialAccountReconfirmation._confirming = done.future;
    try {
      await OfficialAccountReconfirmation._readingCandidate?.result;
      final auth = CommunityAuthService.configuredProvider;
      final original = await _pendingOfficialCandidate();
      if (original == null || auth == null || !viewCurrent()) throw changed;
      bool live() => original.current() && viewCurrent();
      final credentials = await StandaloneAuthService.nativeCredentials();
      if (credentials == null || credentials.username != original.username) {
        throw invalid;
      }
      await StandaloneApiService.verifyCurrentOfficialAccount(credentials);
      if (!live()) throw changed;
      final direct = await _directOwner.authenticateCandidate(
        chooseMethod: chooseMethod,
        current: live,
        databaseScope: () => DatabaseFiles.identity(File(original.personal)),
      );
      if (direct == null) return null;
      if (direct.credential.memberId != original.intake.login.member) {
        throw invalid;
      }
      final before = await _pendingOfficialCandidate();
      if (before == null || !original.matches(before) || !live()) throw changed;
      final id = operationId ?? newUuidV4();
      Future<bool> onScope() async {
        if (!live() || !await original.filesCurrent()) return false;
        await StandaloneAuthService.checkNativeScope(credentials);
        return live();
      }

      final result = await _withExistingCloud(
        original.personal,
        original.shared,
        original.intake.sharedIdentity,
        auth,
        (actual) => auth.checkPendingOfficialChange(
          intake: before.intake,
          username: original.username,
          operationId: id,
          direct: direct,
          current: onScope,
          onActualRequest: actual,
        ),
      );
      final after = await _pendingOfficialCandidate();
      if (after == null ||
          !before.matches(after) ||
          !await onScope() ||
          !await direct.isCurrent()) {
        throw changed;
      }
      return PendingOfficialChangeReview._(after.intake, result, id, after);
    } finally {
      OfficialAccountReconfirmation._confirming = null;
      done.complete();
    }
  }
}
