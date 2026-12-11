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
        liveStatus: true,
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

  Future<bool> hasRetainedWriterReconnect(
    String shared, ReconfirmationRecord record,
  ) async {
    final store = _storeSlot;
    return store != null && store.path == shared && isStandalone &&
        await readRetainedWriterReconnect(store, record, auth: _auth) != null;
  }

  Future<PostBindReapproval?> readPostBindReapproval({
    required String shared,
    required String personal,
    required String username,
    required OwnerLegacyIntakeReader reader,
    required ReconfirmationRecord record,
  }) async {
    final store = _storeSlot;
    if (store == null || store.path != shared || !isStandalone) return null;
    return PostBindReapproval.read(
      store: store,
      auth: _auth,
      record: record,
      username: username,
      personal: personal,
      reader: reader,
    );
  }

  /// The foreground choice obtains new evidence for this exact writer.
  Future<ReconfirmationResult> refreshPostBindReapprovedWriter(
    PostBindReapproval candidate, {
    required String attemptId,
    required OwnerLegacyIntakeReader reader,
    required bool Function() currentView,
  }) async {
    var stage = ReconfirmationStage.refreshScope;
    const stale = AuthFenceWait('reconfirmation_changed');
    void resultGroup(ReconfirmationReason reason) {
      if (stage == ReconfirmationStage.maintenanceOfficial ||
          stage == ReconfirmationStage.maintenanceStatus) {
        RuntimeDiagnostics.reconfirmation(stage, reason);
      }
    }

    try {
      final pending = _inFlight;
      if (pending != null) await pending;
      final store = _storeSlot;
      final generation = _authGen;
      final mode = appMode;
      if (store == null ||
          mode != 'standalone' ||
          !identical(candidate.auth, _auth)) {
        throw stale;
      }
      final evidence = AccessEvidence(store, candidate.prefs);
      bool live() =>
          currentView() &&
          !_disposed &&
          !_changingOfficialAccount &&
          _authGen == generation &&
          mode == appMode &&
          identical(store, _storeSlot);
      Future<bool> current() async =>
          live() &&
          await candidate.currentPrefs() &&
          await _auth.matchesReapprovalStorage(
            candidate.login.owner,
            candidate.storageDigest,
            checkPending: candidate.isMaintenance,
          ) &&
          live();
      Future<void> requireCandidate() async {
        final observed = await PostBindReapproval.read(
          store: store,
          auth: _auth,
          record: candidate.record,
          username: candidate.username,
          personal: candidate.personal,
          reader: reader,
        );
        if (observed == null ||
            !candidate.sameAttempt(observed) ||
            !await current() ||
            !await evidence.attemptCurrent(candidate.attempt)) {
          throw stale;
        }
      }

      if (await mayQuerySharingResult() != MayQueryResult.yes) throw stale;
      await requireCandidate();
      stage = candidate.isMaintenance
          ? ReconfirmationStage.maintenanceOfficial
          : ReconfirmationStage.confirmOfficial;
      final official = await StandaloneAuthService.nativeCredentials();
      if (official == null || official.username != candidate.username) {
        resultGroup(ReconfirmationReason.maintenanceMismatch);
        return const ReconfirmationResult(
          ReconfirmationOutcome.account,
        ).report(stage);
      }
      await StandaloneApiService.verifyCurrentOfficialAccount(official);
      await StandaloneAuthService.checkNativeScope(official);
      await requireCandidate();
      resultGroup(ReconfirmationReason.maintenanceMatch);
      Future<bool> currentOfficialAndSharing() async {
        if (!await current()) return false;
        await StandaloneAuthService.checkNativeScope(official);
        return live();
      }

      stage = candidate.isMaintenance
          ? ReconfirmationStage.maintenanceStatus
          : ReconfirmationStage.refreshStatus;
      final permission = await _auth.readReconfirmationStatus(
        login: candidate.login,
        postBindApproval: candidate,
        binding: candidate.binding,
        current: currentOfficialAndSharing,
        now: _injectedStatusClock,
      );
      final proof = permission.status;
      Future<bool> confirmedNow() async =>
          live() &&
          reconfirmationEvidenceIsFresh(
            age: proof.age,
            expiresAt: permission.expiresAt,
            now: _statusClock(),
          ) &&
          await permission.sessionCurrent() &&
          live();
      if (proof.serverTime.difference(proof.receivedAt).abs() >=
              communityGateFreshMaxAge ||
          !await confirmedNow()) {
        throw stale;
      }
      await requireCandidate();
      resultGroup(ReconfirmationReason.maintenanceMatch);

      stage = ReconfirmationStage.refreshWriter;
      final status = proof.accountStatus;
      if (await _ensureWriterConnection(
            status,
            '',
            await _readStoredConnection(),
            generation,
            mode,
            retryWriterScope: null,
            reconfirmed: proof,
          ) !=
          null) {
        return const ReconfirmationResult(
          ReconfirmationOutcome.device,
        ).report(stage);
      }

      if (candidate.isMaintenance) {
        stage = ReconfirmationStage.refreshAccess;
        final capture = await LocalDbService.withStorageExchange(
          candidate.personal,
          () async {
            await requireCandidate();
            Future<bool> publishingCurrent() async =>
                await confirmedNow() &&
                await candidate.maintenanceFilesCurrent(reader) &&
                await confirmedNow();
            final binding = await AccessBinding.current(
              store,
              candidate.prefs,
              auth: _auth,
              namespace: candidate.login.project,
              dbOwner: () =>
                  reader.readReconfirmationMember(candidate.personal),
            );
            if (binding == null ||
                binding.sessionOwnerId != candidate.login.owner ||
                binding.login != candidate.login.tag ||
                binding.context['state'] != 'active' ||
                binding.context['connection_id'] !=
                    candidate.binding.connection ||
                binding.context['writer_epoch'] != candidate.binding.epoch ||
                binding.configuration != candidate.configuration ||
                !await publishingCurrent()) {
              throw stale;
            }
            final marker = await candidate.beginMaintenance(
              store,
              attemptId: attemptId,
              successfulAt: proof.receivedAt,
              current: publishingCurrent,
            );
            final verified = await evidence.confirm(
              binding,
              candidate.attempt,
              proof.receivedAt,
              current: publishingCurrent,
              migration: false,
              uploadVerified: true,
              liveStatus: true,
              adoptLegacyQueue: candidate.queueOwner == binding.owner,
              reconfirmationId: candidate.record.confirmationId,
              reapprovalProgress: marker,
              expectedMaintenanceIdentity: candidate.identityRaw,
              verifySql: (tx) =>
                  candidate.checkMaintenanceMarker(store, tx, marker),
              onDenialCleared: (tx) async {
                await candidate.checkMaintenanceMarker(store, tx, marker);
                if (await tx.delete(
                      'meta',
                      where: 'key=? AND value=?',
                      whereArgs: [reapprovalProgressKey, marker],
                    ) !=
                    1) {
                  throw stale;
                }
              },
            );
            if (!verified || !await publishingCurrent()) throw stale;
            await store.transaction(
              (tx) => candidate.checkMaintenanceMarker(store, tx, null),
            );
            final installed = await evidence.valid(
              binding,
              DateTime.now(),
              upload: true,
            );
            if (installed?['reconfirmation_id'] !=
                    candidate.record.confirmationId ||
                installed?['queue_owner'] != candidate.queueOwner) {
              throw stale;
            }
            if (candidate.needsOriginWriterAdvance) {
              final advanced = await recordLocalCaptureOrigin(
                store: store,
                confirmation: CaptureOriginConfirmation(
                  binding: binding,
                  attempt: candidate.attempt,
                  owner: candidate.login.owner,
                  current: publishingCurrent,
                ),
                grantId: candidate.binding.grant,
                legacyOnly: true,
                allowWriterAdvance: true,
              );
              if (advanced == CaptureOriginRecordResult.refused) throw stale;
            }
            if (!await hasReconfirmedAccess(
                  store,
                  candidate.record,
                  auth: _auth,
                ) ||
                !await confirmedNow()) {
              throw stale;
            }
            return CaptureOriginConfirmation(
              binding: binding,
              attempt: candidate.attempt,
              owner: candidate.login.owner,
              current: confirmedNow,
            );
          },
        );
        _acceptPostBindWriter(capture, proof, mode);
        return const ReconfirmationResult(ReconfirmationOutcome.saved);
      }

      final capture = await LocalDbService.withStorageExchange(
        candidate.personal,
        () async {
          await requireCandidate();
          if (!await confirmedNow()) throw stale;
          await _activateContext(
            status,
            generation,
            mode,
            reconfirmed: proof,
            verifyRecoverySql: (tx) async {
              await candidate.checkSql(store, tx);
              if (!await confirmedNow()) throw stale;
            },
            onContextWritten: (tx) =>
                candidate.writeProgress(store, tx, attemptId),
          );

          stage = ReconfirmationStage.refreshAccess;
          final verifyActivation = await candidate.guardActivation(
            store,
            attemptId,
          );
          final binding = await AccessBinding.current(
            store,
            candidate.prefs,
            auth: _auth,
            namespace: candidate.login.project,
            dbOwner: () => reader.readReconfirmationMember(candidate.personal),
          );
          if (binding == null ||
              binding.context['state'] != 'active' ||
              binding.context['connection_id'] !=
                  candidate.binding.connection ||
              binding.context['writer_epoch'] != candidate.binding.epoch ||
              binding.database != candidate.attempt.database ||
              binding.configuration != candidate.configuration ||
              binding.sessionOwnerId != candidate.login.owner ||
              binding.login != candidate.login.tag ||
              !await evidence.attemptCurrent(candidate.attempt)) {
            throw stale;
          }
          final verified = await evidence.confirm(
            binding,
            candidate.attempt,
            proof.receivedAt,
            current: confirmedNow,
            migration: false,
            uploadVerified: true,
            liveStatus: true,
            reconfirmationId: candidate.record.confirmationId,
            reapprovalProgress: await store.meta(reapprovalProgressKey),
            expectedMaintenanceIdentity: candidate.identityRaw,
            verifySql: verifyActivation,
            onDenialCleared: (tx) async {
              await tx.delete(
                'meta',
                where: 'key=?',
                whereArgs: [reapprovalProgressKey],
              );
            },
          );
          if (!verified ||
              !await confirmedNow() ||
              (await evidence.valid(
                    binding,
                    DateTime.now(),
                    upload: true,
                  ))?['reconfirmation_id'] !=
                  candidate.record.confirmationId) {
            throw stale;
          }
          return CaptureOriginConfirmation(
            binding: binding,
            attempt: candidate.attempt,
            owner: candidate.login.owner,
            current: confirmedNow,
          );
        },
      );
      await recordLocalCaptureOrigin(
        store: store,
        confirmation: capture,
        grantId: candidate.binding.grant,
        legacyOnly: true,
      );
      if (!await confirmedNow() ||
          !await hasReconfirmedAccess(store, candidate.record, auth: _auth)) {
        throw stale;
      }
      _acceptPostBindWriter(capture, proof, mode);
      return const ReconfirmationResult(ReconfirmationOutcome.saved);
    } on CommunityAccountError catch (error) {
      resultGroup(
        error.serviceUnavailable
            ? ReconfirmationReason.maintenanceUnreadable
            : ReconfirmationReason.maintenanceMismatch,
      );
      if (error.httpStatus == 401 || error.httpStatus == 403) {
        return const ReconfirmationResult(
          ReconfirmationOutcome.account,
        ).report(stage);
      }
      return ReconfirmationResult.fromFailure(
        error,
      ).report(stage, error: error);
    } catch (error) {
      resultGroup(
        error is StateError ||
                error is FormatException ||
                (error is ReconfirmationStatusRejected &&
                    error.reason == ReconfirmationStatusFailure.unavailable)
            ? ReconfirmationReason.maintenanceUnreadable
            : ReconfirmationReason.maintenanceMismatch,
      );
      if (error is AuthFenceWait &&
          error.code == 'reconfirmation_session_changed') {
        return const ReconfirmationResult(
          ReconfirmationOutcome.account,
        ).report(stage);
      }
      if (error is ReconfirmationStatusRejected &&
          error.reason == ReconfirmationStatusFailure.unavailable &&
          !await candidate.currentPrefs()) {
        return const ReconfirmationResult(
          ReconfirmationOutcome.changed,
        ).report(stage);
      }
      return ReconfirmationResult.fromFailure(
        error,
      ).report(stage, error: error);
    }
  }

  void _acceptPostBindWriter(
    CaptureOriginConfirmation? capture,
    ReconfirmationStatus proof,
    String mode,
  ) {
    _captureOriginConfirmation = capture;
    _lastStatus = proof.accountStatus;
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
        status: proof.accountStatus.toGateInput(),
        ageSeconds: 0,
      ),
    );
    _notifyIfChanged();
    CommunityUploadController.instance.wake('recovery');
  }
}
