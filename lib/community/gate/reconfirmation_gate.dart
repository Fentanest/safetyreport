part of 'community_gate.dart';

extension ReconfirmationGate on CommunityGate {
  /// The only post-bind refresh used by the approval. It enters outside the
  /// upload driver, and the first network response cannot claim another writer.
  Future<ReconfirmationResult> refreshReconfirmedWriter(
    ReconfirmationExecution scope,
  ) async {
    var stage = ReconfirmationStage.refreshScope;
    ReconfirmationResult changed() =>
        const ReconfirmationResult(ReconfirmationOutcome.changed).report(stage);
    try {
      final pending = _inFlight;
      if (pending != null) await pending;
      final store = _storeSlot;
      final mode = appMode;
      final generation = _authGen;
      if (store == null ||
          mode != 'standalone' ||
          (await retainedReconfirmation(store))?.confirmationId !=
              scope.record.confirmationId) {
        return changed();
      }
      Future<bool> live() async =>
          !_disposed &&
          !_changingOfficialAccount &&
          generation == _authGen &&
          mode == appMode &&
          identical(store, _storeSlot);
      final prefs = await SharedPreferences.getInstance();
      final evidence = AccessEvidence(store, prefs);
      final attempt = await evidence.begin();
      final alreadyConfirmed = await hasReconfirmedAccess(
        store,
        scope.record,
        requireCaptureOrigin: false,
      );
      final local = await scope.validate(
        allowActive: true,
        requireFresh: false,
        allowConfirmed: alreadyConfirmed,
      );
      final phase = await scope.progress();
      if (!phase.activated ||
          local.login.tag == null ||
          attempt.database != phase.database ||
          !await live() ||
          await mayQuerySharingResult() != MayQueryResult.yes) {
        return changed();
      }
      await scope.requireBound(phase.database);
      stage = ReconfirmationStage.refreshStatus;
      final permission = await scope.readFresh(_auth, local, isCurrent: live);
      final proof = permission.status;
      Future<bool> current() async =>
          await live() && scope.fresh && await permission.sessionCurrent();
      if (!await current() || !await evidence.attemptCurrent(attempt)) {
        return changed();
      }
      final status = proof.accountStatus;
      stage = ReconfirmationStage.refreshWriter;
      final writer = await _ensureWriterConnection(
        status,
        '',
        await _readStoredConnection(),
        generation,
        mode,
        retryWriterScope: null,
        reconfirmed: proof,
      );
      if (writer != null) {
        return const ReconfirmationResult(
          ReconfirmationOutcome.device,
        ).report(stage);
      }

      await scope.validate(allowActive: true, allowConfirmed: alreadyConfirmed);
      await _activateContext(
        status,
        generation,
        mode,
        reconfirmed: proof,
        verifyRecoverySql: (tx) async {
          await scope.checkSql(
            tx,
            local,
            phase,
            allowActive: true,
            allowConfirmed: alreadyConfirmed,
          );
          if (!await current()) {
            throw const AuthFenceWait('reconfirmation_changed');
          }
        },
      );
      stage = ReconfirmationStage.refreshAccess;
      final binding = await AccessBinding.current(
        store,
        prefs,
        auth: _auth,
        namespace: local.login.project,
        dbOwner: scope.readPersonalMember,
      );
      if (binding == null ||
          binding.context['state'] != 'active' ||
          binding.context['connection_id'] != proof.connection ||
          binding.database != phase.database ||
          binding.login != local.login.tag ||
          binding.sessionOwnerId != local.login.owner) {
        return changed();
      }
      final prior = await ConsentHistory(store).latest(binding.owner);
      final confirmed = await evidence.confirm(
        binding,
        attempt,
        proof.receivedAt,
        current: current,
        uploadVerified: true,
        reconfirmationId: scope.record.confirmationId,
        adoptLegacyQueue: await evidence.canAdoptLegacyQueue(
          binding,
          prior,
          proof.receivedAt,
        ),
        verifySql: (tx) => scope.checkSql(
          tx,
          local,
          phase,
          allowActive: true,
          allowConfirmed: alreadyConfirmed,
        ),
      );
      final installed = await evidence.valid(
        binding,
        DateTime.now(),
        upload: true,
      );
      if (!confirmed ||
          installed?['reconfirmation_id'] != scope.record.confirmationId ||
          !await current()) {
        return changed();
      }

      final capture = CaptureOriginConfirmation(
        binding: binding,
        attempt: attempt,
        owner: local.login.owner,
        current: current,
      );
      await recordLocalCaptureOrigin(
        store: store,
        confirmation: capture,
        grantId: local.sql.binding.grant,
        legacyOnly: true,
      );
      if (!await current() ||
          !await hasReconfirmedAccess(store, scope.record)) {
        return changed();
      }
      _captureOriginConfirmation = capture;
      _lastStatus = status;
      _verifiedAt = proof.receivedAt;
      _passedMode = mode;
      _invalidated = false;
      _hardLocalBlock = null;
      _notice = null;
      _checked = true;
      _apply(
        evaluateGate(
          config: configStatus(),
          session: sessionStatus(),
          status: status.toGateInput(),
          ageSeconds: 0,
        ),
      );
      _notifyIfChanged();
      return const ReconfirmationResult(ReconfirmationOutcome.saved);
    } catch (error) {
      ReconfirmationResult.fromFailure(error).report(stage, error: error);
      rethrow;
    }
  }
}
