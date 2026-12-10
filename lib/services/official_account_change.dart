part of 'local_db_service.dart';

/// P/C/R/W/F recovery spans two databases. Personal markers stay durable when
/// an outer community fence fails after a personal commit. No cross-file atomic
/// commit or secure-storage atomicity is claimed.
class _OfficialAccountChange {
  static Future<bool> run({
    int? diagnosticAttempt,
    required bool resetRequired,
    required String targetUsername,
    String? previousUsername,
    int? existingAccountRevision,
    bool unknownPreviousAccount = false,
    Future<void> Function()? verifyReauthentication,
    Future<void> Function(CommunityStore)? saveReauthentication,
    Future<bool> Function()? readRemoteResetRequired,
    required bool allowCompletedRecovery,
    required bool requestRestart,
    Future<bool> Function()? confirmReset,
    Future<bool> Function()? remoteResetRequired,
    void Function()? checkMemoryScope,
    Future<void> Function({AccountChangeGuard? guard})? releaseBinding,
    SharedScopeReader Function(CommunityStore store)? scopeReader,

    /// 시험용 명시 루트(인자·생성자 주입). 없으면 플랫폼 확정 루트를 쓴다.
    String? scopeRoot,
    CommunityAccountError? retiredSessionError,
  }) async {
    if (targetUsername.trim().isEmpty) {
      throw ForeignDatabaseException('안전신문고 로그인 계정을 확인하지 못했어요.');
    }
    if (SyncOperationAdmission.hasOwner) {
      throw DbBusyException(SyncOperationAdmission.busyMessage(null));
    }
    // Fail-closed: 판정기 미주입이면 옛 nullable 경로로 떨어지지 않고 거절한다.
    // 통합에서 배선 한 줄이 빠지면 세 번 불합격한 그 구멍이 조용히 되살아나기
    // 때문이다. 이 거절은 이번 변경만 멈추고 평소 개인 사용은 잠그지 않는다.
    final readerFactory = scopeReader;
    if (readerFactory == null) {
      throw ForeignDatabaseException('공유 상태를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.');
    }
    // 진입 게이트는 로컬 주인(직접 번호 + 폰 DB 표식)만 고정한다.
    // 실행 모드는 아래 SharedScopeAssessment가 정한다.
    final path = await LocalDbService.getDbPath();
    if (verifyReauthentication != null &&
        (await LocalOwnerChange._hasJournal(path) ||
            await LocalOwnerChange._hasExchange(path))) {
      throw const AccountChangeFailure('identity_changed');
    }
    final (:kakao, :identity, :snapshot) =
        await LocalDbService.requireLocalOwnerForChange();
    final auth = CommunityAuthService.instance;
    final authState = auth.state.value;
    final authRevision = auth.accountIdentityRevision;
    final target = officialChangeTargetDigest(targetUsername);
    final probeStore = await CommunityStore.open(scopeRoot: scopeRoot);
    // 첫 local revocation은 새 personal phase·effect를 만들기 전에 원 assessment로
    // 먼저 commit한다. 미완료 personal이 있으면 fence가 wait하므로, 재개는
    // 기록된 fence receipt 검증(같은 changeId)으로만 한다.
    final gateAssessment = await readerFactory(probeStore).assess(
      preserveOfficialTarget: existingAccountRevision != null && !resetRequired
          ? target : null,
    );
    if (gateAssessment.kind == SharedScopeKind.unavailable) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.owner,
        RuntimeDiagStage.error,
        code: 'unavailable',
        call: diagnosticAttempt,
      );
      throw ForeignDatabaseException('공유 상태를 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.');
    }
    final initialPending = await LocalDbService.getMeta(
      LocalDbService.officialChangePendingKey,
    );
    final initialPhaseRaw = await LocalDbService.getMeta(
      LocalDbService.officialChangePhaseKey,
    );
    final initialPhase = _parsePhase(initialPhaseRaw);
    final initialOwner = await LocalDbService.dbOwner();
    final initialOwnerChange = await LocalDbService.getMeta(
      LocalDbService.localOwnerChangeCommitKey,
    );
    final initialLocal = gateAssessment.local;
    final recoveringCompleted =
        allowCompletedRecovery &&
        initialPending == null &&
        initialPhase?['stage'] == 'completed' &&
        initialPhase?['target'] == target;
    final existingRecovery = initialPending != null || recoveringCompleted;
    final personalResume =
        gateAssessment.kind == SharedScopeKind.pending &&
        gateAssessment.reason == 'personal_change_pending';
    final ownOfficialScopeResume =
        existingRecovery &&
        initialPhase != null &&
        initialPhase['owner'] == kakao &&
        initialPhase['target'] == target &&
        gateAssessment.matchesOwnInterruptedOfficialScope(
          operationId: initialPhase['operation_id'] as String,
          targetDigest: target,
          phaseFingerprint: initialPhase['fingerprint'] as String,
        );
    if (gateAssessment.kind == SharedScopeKind.pending &&
        !personalResume &&
        !ownOfficialScopeResume) {
      // 공유 전환·미완료 원격 의무가 먼저다. 덮어쓰지 않고 대기한다.
      throw const AuthFenceWait('local_scope_transition_pending');
    }
    if (initialPending != null &&
        initialPhase != null &&
        (initialPhase['owner'] != kakao || initialPhase['target'] != target)) {
      throw const AccountChangeFailure('recovery_scope');
    }
    // 공유 중(정상 세션·일치 identity·stable authority)의 신규 변경만 원격·설치
    // 경로를 쓴다. 재개와 나머지는 언제나 로컬 revocation 경로(206 요청 0회)다.
    final sharedMode =
        !existingRecovery &&
        gateAssessment.authenticatedScopeMatches &&
        !gateAssessment.canPreserveReconfirmedOfficialScope;
    if (retiredSessionError != null &&
        (sharedMode || !_sharingSessionRetired(auth))) {
      throw retiredSessionError;
    }
    // 미완료 personal의 재개 때만 기록된 changeId를 재사용한다. 그래야 fence가
    // 같은 변경의 적법한 재개로 보고 receipt를 검증한다. 새로 시작하는 시도는
    // 항상 새 changeId다. 기록을 재사용하면 그 사이 정상적으로 바뀐 공유 상태
    // (context 추가 등) 때문에 재개 검증이 영원히 실패해 새 변경이 막힌다.
    // target이 바뀌면 재사용하지 않는다(미완료 변경이 새 변경을 막는 게 맞다).
    var fenceChangeId = newUuidV4();
    final resumingChange = personalResume || ownOfficialScopeResume;
    if (resumingChange) {
      final phaseFenceId =
          initialPhase != null &&
                  initialPhase['target'] == target &&
                  initialPhase['fence_change_id'] is String &&
                  (initialPhase['fence_change_id'] as String).isNotEmpty
              ? initialPhase['fence_change_id'] as String
              : null;
      if (phaseFenceId != null) {
        fenceChangeId = phaseFenceId;
      } else {
        try {
          final raw = await probeStore.meta(sharedScopeChangeRecordKey);
          if (raw != null) {
            final record = jsonDecode(raw) as Map;
            final changeId = record['change_id'];
            if (record['v'] == 1 &&
                record['target_digest'] == target &&
                changeId is String &&
                changeId.isNotEmpty) {
              fenceChangeId = changeId;
            }
          }
        } catch (_) {
          // 손상된 기록은 fence가 wait로 닫는다. 여기서 덮어쓰지 않는다.
        }
      }
    }
    if (unknownPreviousAccount &&
        initialPending == null &&
        (initialPhase == null ||
            (initialPhase['stage'] == 'completed' && initialPhase['target'] == target)) &&
        gateAssessment.kind != SharedScopeKind.provenAbsent) {
      throw const AccountChangeFailure('configuration_changed');
    }
    var adoptingLegacyFence =
        personalResume &&
        initialPhase != null &&
        initialPhase['target'] == target &&
        (initialPhase['fence_change_id'] is! String ||
            (initialPhase['fence_change_id'] as String).isEmpty) &&
        const {'prepared', 'central_released', 'personal_reset'}.contains(
          initialPhase['stage'],
        );
    var closingOwnOfficialScope = ownOfficialScopeResume;
    var closedOwnOfficialScope = false;
    final sameAccountWithoutPersonalChange =
        existingAccountRevision != null &&
        !resetRequired &&
        initialPending == null &&
        initialPhaseRaw == null;
    if (sameAccountWithoutPersonalChange &&
        verifyReauthentication != null &&
        (initialOwner != kakao || initialOwnerChange != null ||
            await LocalOwnerChange._hasJournal(path) ||
            await LocalOwnerChange._hasExchange(path))) {
      throw const AccountChangeFailure('identity_changed');
    }
    var reauthentication =
        sameAccountWithoutPersonalChange && verifyReauthentication != null;
    var preserveLocalScope = false;
    void memory() {
      if (!identical(authState, auth.state.value) ||
          auth.accountIdentityRevision != authRevision) {
        throw const AccountChangeFailure('auth_changed');
      }
      checkMemoryScope?.call();
    }

    Future<void> refresh() async {
      memory();
      if ((preserveLocalScope || reauthentication) &&
          (await LocalDbService.getDbPath() != path ||
              await DatabaseFiles.identity(File(path)) !=
                  initialLocal?.databaseIdentity ||
              await LocalOwnerChange._hasJournal(path) ||
              await LocalOwnerChange._hasExchange(path))) {
        throw const AccountChangeFailure('identity_changed');
      }
      // 게이트와 같은 로컬 기준 + 판정 종류를 대조한다. 세션 출현·소실과 로컬 주인
      // 변경(재확인 포함, A→B→A 되돌림 포함)이 있으면 진행을 버린다.
      // 읽기 실패를 다른 모드로 바꾸지 않는다(없으면 그대로 없음).
      final snapshotNow = await LocalDbService.assessLocalOwner();
      if (snapshotNow != snapshot) {
        throw const AccountChangeFailure('identity_changed');
      }
      final now = await readerFactory(probeStore).assess();
      if ((preserveLocalScope || reauthentication) &&
          now.scopeStamp != gateAssessment.scopeStamp) {
        throw const AccountChangeFailure('identity_changed');
      }
      if (reauthentication) {
        await verifyReauthentication!();
        memory();
        return;
      }
      // 세션 자체가 바뀌어도 버린다. 판정 종류가 우연히 같아(presentStable 유지)
      // 종류 대조를 통과해도 주인·인스턴스가 다르면 다른 공유 상태다.
      // 우리 revocation·공유 effect는 세션 키를 쓰지 않으므로 이 셋은 바뀌지 않는다.
      final session0 = gateAssessment.session;
      final session1 = now.session;
      final sessionChanged =
          session0?.kind != session1?.kind ||
          session0?.ownerId != session1?.ownerId ||
          session0?.loginInstance != session1?.loginInstance;
      if (sessionChanged) {
        throw const AccountChangeFailure('identity_changed');
      }
      if (sharedMode) {
        // 공유 모드의 전환(transitioning)은 officialScope(controller)가 몰고
        // 간다. refresh는 로컬 주인·세션 교체만 보고 판정 종류는 controller에
        // 맡긴다. controller가 경합·잔여 전이를 막으면 그 판정이 선다.
        if (await LocalDbService.getDbPath() != path) {
          throw const AccountChangeFailure('identity_changed');
        }
        memory();
        return;
      }
      // 우리 손으로 만든 흔적은 경로 변경이 아니다. 나머지는 버린다.
      // - ownPending: 같은 fence changeId·target의 personal pending(우리 prepare).
      //   <2.7.6 레거시 phase는 adopt_fence 커밋 전 1회만 personalChangeId==null 허용.
      final ownPending =
          now.kind == SharedScopeKind.pending &&
          now.reason == 'personal_change_pending' &&
          now.local?.personalTargetDigest == target &&
          (now.local?.personalChangeId == fenceChangeId ||
              (adoptingLegacyFence && now.local?.personalChangeId == null));
      final ownOfficialScopePending =
          closingOwnOfficialScope &&
          initialPhase != null &&
          now.matchesOwnInterruptedOfficialScope(
            operationId: initialPhase['operation_id'] as String,
            targetDigest: target,
            phaseFingerprint: initialPhase['fingerprint'] as String,
          );
      var ownRecord = false;
      try {
        final raw = await probeStore.meta(sharedScopeChangeRecordKey);
        if (raw != null) {
          final record = jsonDecode(raw) as Map;
          ownRecord =
              record['v'] == 1 &&
              record['target_digest'] == target &&
              record['change_id'] == fenceChangeId;
        }
      } catch (_) {}
      final completedRecoveryAllowed =
          recoveringCompleted &&
          (now.kind == gateAssessment.kind ||
              (closedOwnOfficialScope &&
                  now.kind == SharedScopeKind.presentStable));
      // 우리 기록 아래 presentStable 또는 provenAbsent이면 경로 변경이 아니다.
      // fence가 만든 기록(provenAbsent→presentStable), 우리 F 커밋(pending→
      // presentStable 또는 provenAbsent 로컬 재개의 pending→provenAbsent)이
      // 그 경우다. 세션 출현·교체는 위 sessionChanged가 이미 막는다.
      final stableUnderOwnRecord =
          ownRecord &&
          (now.kind == SharedScopeKind.presentStable ||
              now.kind == SharedScopeKind.provenAbsent);
      if (now.kind == SharedScopeKind.unavailable ||
          (now.kind == SharedScopeKind.pending &&
              !ownPending &&
              !ownOfficialScopePending) ||
          (!ownPending &&
              !ownOfficialScopePending &&
              !completedRecoveryAllowed &&
              !stableUnderOwnRecord &&
              (now.kind != gateAssessment.kind ||
                  now.authenticatedScopeMatches != sharedMode))) {
        throw const AccountChangeFailure('identity_changed');
      }
      if (await LocalDbService.getDbPath() != path) {
        throw const AccountChangeFailure('identity_changed');
      }
      memory();
    }

    // 원격 binding 변경은 공유가 켜져 있을 때의 별도 의무다.
    // 로컬 revocation 경로는 서버에 묻지 않고 끝까지 간다.
    bool remote = false;
    if (sharedMode && reauthentication) {
      // The read-only check may discover a real server-side change. It does
      // not retire a session or publish a sharing denial on lookup failure.
      await refresh();
      final readRemote = readRemoteResetRequired;
      if (readRemote == null) {
        throw const AccountChangeFailure('remote_scope_unverified');
      }
      try {
        remote = await readRemote();
      } on CommunityAccountError catch (error) {
        if (!error.serviceUnavailable || error.isAuth || error.isForbidden) {
          rethrow;
        }
        // Only the personal save can proceed without a server result.
        // Keep all existing remote obligations and sharing evidence.
      }
      await refresh();
      reauthentication = !remote;
      if (remote) await AuthProductLifecycle.ensureInstalled();
    } else if (sharedMode) {
      // Installation must not wait on its own account-change admission.
      await AuthProductLifecycle.ensureInstalled();
      try {
        remote = await remoteResetRequired?.call() ?? false;
      } on CommunityAccountError catch (e) {
        if (!e.isAuth || !_sharingSessionRetired(auth)) rethrow;
        // No admission or effects yet. Re-read the local and shared evidence
        // so the account change enters the normal D213 revocation path.
        checkMemoryScope?.call();
        if (await LocalDbService.getDbPath() != path ||
            await LocalDbService.assessLocalOwner() != snapshot) {
          throw const AccountChangeFailure('identity_changed');
        }
        return run(
          resetRequired: resetRequired,
          existingAccountRevision: existingAccountRevision,
          unknownPreviousAccount: unknownPreviousAccount,
          verifyReauthentication: verifyReauthentication,
          saveReauthentication: saveReauthentication,
          readRemoteResetRequired: readRemoteResetRequired,
          targetUsername: targetUsername,
          allowCompletedRecovery: allowCompletedRecovery,
          requestRestart: requestRestart,
          confirmReset: confirmReset,
          checkMemoryScope: checkMemoryScope,
          releaseBinding: releaseBinding,
          scopeReader: readerFactory,
          scopeRoot: scopeRoot,
          retiredSessionError: e,
        );
      }
    }
    await refresh();
    if (existingAccountRevision != null &&
        existingAccountRevision != initialLocal?.configurationRevision) {
      throw const AccountChangeFailure('configuration_changed');
    }
    if (reauthentication) {
      final saved = await SyncOperationAdmission.runAccountChange<bool?>(
        (guard) {
          return LocalDbService._withFileExclusive(() async {
            await guard.check();
            final d = await LocalDbService.db;
            if (!mapEquals((await LocalDbService.readLocalSharedEvidence()).values,
                    initialLocal!.values) ||
                await LocalDbService.dbOwner() != initialOwner ||
                await _readMeta(d, LocalDbService.officialChangePendingKey) != null ||
                await _readMeta(d, LocalDbService.officialChangePhaseKey) != null ||
                await _readMeta(d, LocalDbService.localOwnerChangeCommitKey) != null) {
              throw const AccountChangeFailure('identity_changed');
            }
            final restart = requestRestart ||
                await _readMeta(d, LocalDbService.officialRestartKey) == 'true';
            await guard.write('same_official_account', (tx) async {
              await gateAssessment.requireUnchangedScope(tx);
              await verifyReauthentication!();
            });
            // The final community check and commit must finish before
            // publishing preferences, which SQLite cannot roll back.
            if (requestRestart) {
              await d.transaction((personal) =>
                  _meta(personal, LocalDbService.officialRestartKey, 'true'));
            }
            await guard.check();
            await saveReauthentication?.call(guard.store);
            return restart;
          }, recoverOwnerChange: false);
        },
        null,
        openStore: () async => probeStore,
        refreshScope: refresh,
        checkMemory: memory,
        heartbeatInterval: LocalDbService.accountChangeHeartbeatInterval,
      );
      if (saved == null) {
        throw DbBusyException(
          SyncOperationAdmission.busyMessage(await SyncOperationAdmission.busyRemaining()),
        );
      }
      return saved;
    }
    final needsPreparation =
        !existingRecovery &&
        (resetRequired ||
            remote ||
            (initialPhase?['stage'] == 'completed' &&
                initialPhase?['target'] != target));
    preserveLocalScope =
        existingAccountRevision != null &&
        retiredSessionError == null &&
        !sharedMode &&
        !remote &&
        !resetRequired &&
        initialOwner == kakao &&
        initialOwnerChange == null &&
        initialPending == null &&
        initialPhaseRaw == null &&
        gateAssessment.canPreserveOfficialScope;
    if (!needsPreparation &&
        !existingRecovery &&
        sameAccountWithoutPersonalChange &&
        !preserveLocalScope &&
        !sharedMode) {
      throw const AccountChangeFailure('configuration_changed');
    }
    AccountChangePreparation? preparation;
    File? privateBackup;
    AccountRecoveryAttempt? recoveryAttempt;
    final privateRoot =
        identical(
          LocalDbService.accountBackupDirectory,
          AppStoragePaths.exportsRoot,
        )
        ? null
        : LocalDbService.accountBackupDirectory();
    Future<Map<String, String>> scope(AccountChangeGuard guard) async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final liveIdentity =
          await LocalDbService.accountChangeIdentity() ??
          await LocalDbService.readLocalOwnerChangeIdentity() ??
          identity;
      return {
        'owner': kakao,
        'identity': liveIdentity.kakaoId,
        'fingerprint': liveIdentity.fingerprint,
        'connected_at': liveIdentity.connectedAt,
        'target': target,
        'dataset': guard.datasetId,
        'work_generation': guard.generation,
        'auth_revision': '$authRevision',
        'config_revision': '${prefs.getInt('native_config_generation') ?? 0}',
        'db_path': path,
        'db_identity': await DatabaseFiles.identity(File(path)),
      };
    }

    try {
      if (needsPreparation) {
        if (confirmReset == null || !await confirmReset()) {
          throw ForeignDatabaseException(LocalDbService.officialResetMessage);
        }
        await refresh();
        if (releaseBinding == null && sharedMode) {
          throw ForeignDatabaseException('계정 변경을 준비하지 못했어요.');
        }
        final prepared =
            await SyncOperationAdmission.runAccountChange<
              AccountChangePreparation?
            >(
              (guard) async {
                if (!personalResume && previousUsername != null) {
                  await guard.check();
                  await OfficialAccountChangeDisplay.remember(
                    changeId: fenceChangeId,
                    previousUsername: previousUsername,
                    targetUsername: targetUsername,
                  );
                  await guard.check();
                }
                if (!sharedMode) {
                  // revocation을 personal 백업보다 먼저 commit한다(순서 주의).
                  final attempt = await readerFactory(guard.store).assess();
                  final receipt = await prepareLocalOfficialScopeChange(
                    guard: guard,
                    expectedAssessment: attempt,
                    changeId: fenceChangeId,
                    targetDigest: target,
                  );
                  await receipt.requireCurrent(guard);
                }
                Future<AccountChangePreparation?> runEffect() =>
                    LocalDbService._withFileExclusive(() async {
                    try {
                      await guard.check();
                      final d = await LocalDbService.db;
                      if (await LocalDbService.dbOwner() != kakao &&
                          await LocalDbService.dbOwner() != null) {
                        throw const AccountChangeFailure('identity_changed');
                      }
                      if (await LocalDbService.getMeta(
                                LocalDbService.officialChangePendingKey,
                              ) !=
                              initialPending ||
                          jsonEncode(await _phase()) !=
                              jsonEncode(initialPhase)) {
                        throw const AccountChangeFailure('phase_changed');
                      }
                      recoveryAttempt = await AccountRecoveryFiles.beginAttempt(
                        rootOverride: privateRoot,
                      );
                      privateBackup = recoveryAttempt!.file;
                      late String digest;
                      await d.transaction((tx) async {
                        digest = await DatabaseFingerprint.capture(
                          (body) => body(tx.rawQuery),
                        );
                        await copyReadOnlyDatabaseSnapshot(
                          path,
                          privateBackup!.path,
                          sourceSnapshot: tx,
                        );
                      });
                      final check = await openAppDatabase(
                        privateBackup!.path,
                        readOnly: true,
                        singleInstance: false,
                      );
                      try {
                        final copied = await SqliteReadSnapshot.run(
                          execute: check.execute,
                          read: check.rawQuery,
                          body: (read) =>
                              DatabaseFingerprint.capture((body) => body(read)),
                        );
                        if (copied != digest) {
                          throw const AccountChangeFailure('backup_changed');
                        }
                      } finally {
                        await check.close();
                      }
                      await guard.check();
                      return AccountChangePreparation(
                        await scope(guard),
                        digest,
                        await AccountRecoveryFiles.phasePath(
                          privateBackup!,
                          rootOverride: privateRoot,
                        ),
                      );
                    } finally {
                      await LocalDbService.closeDb();
                    }
                    });
                return _scopedEffect(
                  sharedMode: sharedMode,
                  guard: guard,
                  digest: target,
                  effect: runEffect,
                );
              },
              null,
              refreshScope: refresh,
              checkMemory: memory,
              heartbeatInterval: LocalDbService.accountChangeHeartbeatInterval,
            );
        if (prepared == null) {
          throw DbBusyException(SyncOperationAdmission.busyMessage(null));
        }
        preparation = prepared;
        final onPrepared = LocalDbService.onAccountChangePrepared;
        if (onPrepared != null) {
          await onPrepared(privateBackup!);
        }
        await refresh();
      }

      final result = await SyncOperationAdmission.runAccountChange<bool?>(
        (guard) async {
          if (preserveLocalScope) {
            return LocalDbService._withFileExclusive(() async {
              await guard.check();
              final d = await LocalDbService.db;
              final local = await LocalDbService.readLocalSharedEvidence();
              if (!mapEquals(local.values, initialLocal!.values) ||
                  await LocalDbService.dbOwner() != initialOwner) {
                throw const AccountChangeFailure('identity_changed');
              }
              await _personal(
                guard,
                d,
                'owner',
                (tx) async {
                  final pinned = {
                    LocalDbService.officialChangePhaseKey: initialPhaseRaw,
                    LocalDbService.officialChangePendingKey: initialPending,
                    LocalDbService.localOwnerChangeCommitKey: initialOwnerChange,
                    LocalDbService.kakaoMemberMetaKey: initialOwner,
                  };
                  for (final entry in pinned.entries) {
                    if (await _readMeta(tx, entry.key) != entry.value) {
                      throw const AccountChangeFailure('phase_changed');
                    }
                  }
                  await _recordOwner(tx, kakao, requestRestart);
                },
                validate: gateAssessment.requirePreservedOfficialScope,
              );
              await guard.check();
              return await _readMeta(d, LocalDbService.officialRestartKey) ==
                  'true';
            }, recoverOwnerChange: false);
          }
          RemoteBindingDisposition? revocationDisposition;
          if (!sharedMode && !existingRecovery) {
            final attempt = await readerFactory(guard.store).assess();
            final committed = await _revocationCommitted(
              guard.store,
              attempt,
              fenceChangeId,
              target,
            );
            if (committed != null) {
              // 이 변경의 revocation은 이미 commit됐다(앞선 fence·scope A).
              // 다시 fence하면 우리 회전(rotation) 뒤 sql stamp가 달라져
              // 재개가 영원히 막힌다. 가벼운 재확인(refresh+guard)으로 간다.
              // 세션 교체·공유 상태 변경은 refresh가 버린다.
              await refresh();
              await guard.check();
              revocationDisposition = committed;
            } else {
              // 같은 changeId 재개는 fence가 receipt 검증 뒤 no-op으로 돌려준다.
              final receipt = await prepareLocalOfficialScopeChange(
                guard: guard,
                expectedAssessment: attempt,
                changeId: fenceChangeId,
                targetDigest: target,
              );
              await receipt.requireCurrent(guard);
              revocationDisposition = receipt.remoteDisposition;
            }
          }
          Future<bool?> runEffect() =>
              LocalDbService._withFileExclusive(() async {
              Database? openedForCleanup;
              try {
                await guard.check();
                final d = await LocalDbService
                    .db; // Open/migrate BEFORE community tx.
                openedForCleanup = d;
                await guard.check();
                final owner = await LocalDbService.dbOwner();
                final prefs = await SharedPreferences.getInstance();
                final quarantined =
                    owner == null &&
                    prefs.getBool(AppPrefsKeys.communityOwnerQuarantined) ==
                        true;
                if (quarantined || (owner != null && owner != kakao)) {
                  throw ForeignDatabaseException('카카오 계정에 연결된 자료인지 확인하지 못했어요.');
                }
                await guard.check();
                final pending = await LocalDbService.getMeta(
                  LocalDbService.officialChangePendingKey,
                );
                var phase = await _phase();
                if (phase != null &&
                    ((phase['stage'] == 'completed') == (pending != null))) {
                  throw const AccountChangeFailure('inconsistent_phase');
                }
                // Settings reset or an imported DB can erase the previous username
                // while retaining a completed target fence. A different candidate is
                // a NEW confirmed change, never a no-op or an unconditional retirement.
                final completedTargetChanged =
                    phase?['stage'] == 'completed' &&
                    phase?['target'] != target;
                final recovering =
                    pending != null ||
                    (allowCompletedRecovery &&
                        phase?['stage'] == 'completed' &&
                        phase?['target'] == target);
                if (recovering && phase != null) {
                  // 단계 1: 읽기 전용 선행 검증(실패 시 community.db·개인 DB 무변경).
                  // owner·target이 같으면 재로그인(connected_at 변경)·206↔로컬 전환·
                  // 서로 다른 두 206 userId(§6 Option B) 모두 로컬 철회 경로(HTTP 0회)로
                  // 마무리한다.
                  final backupPath = phase['backup'] as String;
                  final backupFile = File(backupPath);
                  final ownsPrivateBackup = await AccountRecoveryFiles.ownsPath(
                    backupFile,
                    rootOverride: privateRoot,
                  );
                  final legacyPublicBackup =
                      !ownsPrivateBackup && backupPath.startsWith('/storage/');
                  if (phase['owner'] != kakao ||
                      phase['target'] != target ||
                      (!legacyPublicBackup &&
                          (phase['stage'] != 'completed' ||
                              !ownsPrivateBackup) &&
                          !await backupFile.exists())) {
                    throw const AccountChangeFailure('recovery_scope');
                  }
                  await _verifyRecovery(guard, phase);
                  if (phase['stage'] == 'personal_reset' &&
                      !await _resetIsEmpty(d)) {
                    throw const AccountChangeFailure('recovery_data_changed');
                  }
                  if (phase['stage'] == 'completed') {
                    // §2.6: completed 단계 !sharedMode 재개는 가짜 pending fence를
                    // 쓰지 않는다. 자기 officialScope transitioning만 남아 있으면
                    // auth_authority만 reauth_required로 안전 종결한다.
                    await guard.check();
                    if (await LocalDbService.getMeta(
                          LocalDbService.officialRestartKey,
                        ) !=
                        'true') {
                      throw const AccountChangeFailure('recovery_restart');
                    }
                    if (closingOwnOfficialScope) {
                      final attempt = await readerFactory(guard.store).assess();
                      await closeCompletedOwnOfficialScope(
                        guard: guard,
                        expectedAssessment: attempt,
                        operationId: phase['operation_id'] as String,
                        targetDigest: target,
                        phaseFingerprint: phase['fingerprint'] as String,
                      );
                      closingOwnOfficialScope = false;
                      closedOwnOfficialScope = true;
                      await guard.check();
                    }
                    await AccountRecoveryFiles.removeCompleted(
                      File(phase['backup'] as String),
                      rootOverride: privateRoot,
                    );
                    return true;
                  }
                  // 단계 2: 미완료 단계 로컬 철회 fence 확보(§2.4 + §2.7).
                  var attempt = await readerFactory(guard.store).assess();
                  final committed = await _revocationCommitted(
                    guard.store,
                    attempt,
                    fenceChangeId,
                    target,
                  );
                  if (committed != null) {
                    if (committed == RemoteBindingDisposition.notApplicable) {
                      final presence = attempt.evaluateSharedPresence();
                      if (presence.kind == SharedScopeKind.pending) {
                        throw const AuthFenceWait(
                          'local_scope_transition_pending',
                        );
                      }
                      if (presence.kind == SharedScopeKind.unavailable) {
                        throw AuthFenceWait(
                          presence.reason ?? 'shared_scope_unavailable',
                        );
                      }
                      if (presence.kind == SharedScopeKind.presentStable) {
                        final receipt = await prepareLocalOfficialScopeChange(
                          guard: guard,
                          expectedAssessment: attempt,
                          changeId: fenceChangeId,
                          targetDigest: target,
                          upgradeNotApplicable: true,
                        );
                        await receipt.requireCurrent(guard);
                        revocationDisposition = receipt.remoteDisposition;
                        // R ack 유실(guard.datasetId == to_dataset) 경로에서도
                        // W에 pending이 기록되도록 R 분기 앞에서 phase를 갱신한다.
                        phase = {
                          ...phase,
                          'remote_disposition': _dispositionName(
                            receipt.remoteDisposition,
                          ),
                        };
                      } else {
                        await refresh();
                        await guard.check();
                        revocationDisposition = committed;
                      }
                    } else {
                      await refresh();
                      await guard.check();
                      revocationDisposition = committed;
                    }
                  } else {
                    if (phase['stage'] == 'local_revoked') {
                      throw const AuthFenceWait(
                        'local_scope_transition_pending',
                      );
                    }
                    if (phase['fence_change_id'] is! String ||
                        (phase['fence_change_id'] as String).isEmpty) {
                      phase = {...phase, 'fence_change_id': fenceChangeId};
                      await _save(
                        guard,
                        d,
                        'adopt_fence',
                        phase,
                        pending: true,
                      );
                      adoptingLegacyFence = false;
                      attempt = await readerFactory(guard.store).assess();
                    }
                    final localFp = LocalDbService.localOwnerFingerprint(kakao);
                    final phaseFp = phase['fingerprint'] as String;
                    final phaseAuthOwnerId = phase['auth_owner_id'] as String?;
                    final receipt = await prepareLocalOfficialScopeChange(
                      guard: guard,
                      expectedAssessment: attempt,
                      changeId: fenceChangeId,
                      targetDigest: target,
                      unfencedRecovery: UnfencedOfficialScopeRecovery(
                        phaseFingerprint: phaseFp,
                        phaseIsLocal: phaseFp == localFp,
                        phaseAuthOwnerId: phaseAuthOwnerId,
                        ownOfficialScopeOpId: closingOwnOfficialScope
                            ? phase['operation_id'] as String
                            : null,
                      ),
                    );
                    if (closingOwnOfficialScope) {
                      closingOwnOfficialScope = false;
                      closedOwnOfficialScope = true;
                    }
                    await receipt.requireCurrent(guard);
                    revocationDisposition = receipt.remoteDisposition;
                  }
                } else if (!recovering) {
                  phase = null;
                }
                if (!(resetRequired ||
                    remote ||
                    pending != null ||
                    completedTargetChanged)) {
                  await _personal(
                    guard,
                    d,
                    'owner',
                    (tx) => _recordOwner(tx, kakao, requestRestart),
                  );
                  await guard.check();
                  return await LocalDbService.getMeta(
                        LocalDbService.officialRestartKey,
                      ) ==
                      'true';
                }
                if (phase == null) {
                  final ticket = preparation;
                  if (ticket == null || privateBackup == null) {
                    throw const AccountChangeFailure('preparation_missing');
                  }
                  late String currentDigest;
                  await d.transaction((tx) async {
                    currentDigest = await DatabaseFingerprint.capture(
                      (body) => body(tx.rawQuery),
                    );
                  });
                  if (!ticket.matches(await scope(guard), currentDigest)) {
                    throw const AccountChangeFailure('preparation_changed');
                  }
                  final backup = await AccountRecoveryFiles.phasePath(
                    privateBackup!,
                    rootOverride: privateRoot,
                  );
                  await guard.check();
                  final sharedOwnerId = gateAssessment.sharedOwnerId;
                  phase = {
                    'v': 1,
                    'stage': 'prepared',
                    'fingerprint': identity.fingerprint,
                    if (sharedOwnerId != null &&
                        sharedOwnerId.isNotEmpty &&
                        sharedScopeOwnerFingerprint(sharedOwnerId) ==
                            identity.fingerprint)
                      'auth_owner_id': sharedOwnerId,
                    'connected_at': identity.connectedAt,
                    'fence_change_id': fenceChangeId,
                    'context_before': guard.contextSnapshot,
                    'owner': kakao,
                    'target': target,
                    'operation_id': guard.operationId,
                    'receipt_key': guard.receiptKey,
                    'receipt_owner': guard.leaseToken,
                    'receipt_generation': guard.generation,
                    'backup': backup,
                    'from_dataset': guard.datasetId,
                    'to_dataset': newUuidV4(),
                  };
                  await _save(guard, d, 'P', phase, pending: true);
                  await guard.check();
                }
                if (phase['stage'] == 'prepared') {
                  if (releaseBinding == null && sharedMode) {
                    throw ForeignDatabaseException('계정 변경이 끝났는지 다시 확인해 주세요.');
                  }
                  await guard.check();
                  if (sharedMode) {
                    await releaseBinding!(
                      guard: guard,
                    ); // HTTP/secure storage outside tx.
                    await guard.check();
                    phase = {
                      ...phase,
                      'stage': 'central_released',
                      'operation_id': guard.operationId,
                      'receipt_key': guard.receiptKey,
                      'receipt_owner': guard.leaseToken,
                      'receipt_generation': guard.generation,
                    };
                  } else {
                    // 로컬 revocation: 원격 해제를 건너뛴다. 성공 가짜 기록을
                    // 남기지 않고 처분(not_applicable|pending)을 명시한다.
                    // 서버 binding 갱신은 공유 쪽 별도 의무다.
                    phase = {
                      ...phase,
                      'stage': 'local_revoked',
                      'remote_disposition': _dispositionName(
                        revocationDisposition ??
                            RemoteBindingDisposition.pending,
                      ),
                      'operation_id': guard.operationId,
                      'receipt_key': guard.receiptKey,
                      'receipt_owner': guard.leaseToken,
                      'receipt_generation': guard.generation,
                    };
                  }
                  await _save(guard, d, 'C', phase, pending: true);
                }
                if (phase['stage'] == 'central_released' ||
                    phase['stage'] == 'local_revoked') {
                  await guard.check();
                  if (guard.datasetId == phase['from_dataset']) {
                    phase = {
                      ...phase,
                      'operation_id': guard.operationId,
                      'receipt_key': guard.receiptKey,
                      'receipt_owner': guard.leaseToken,
                      'receipt_generation': guard.generation,
                      'context_before': guard.contextSnapshot,
                    };
                    await _save(
                      guard,
                      d,
                      'rotation_intent',
                      phase,
                      pending: true,
                    );
                    await guard.write('R', (tx) async {
                      await guard.deactivate(tx);
                      await guard.rotate(tx, phase!['to_dataset'] as String);
                    });
                  } else {
                    await _verifyRecovery(guard, phase);
                  }
                  await guard.check();
                  phase = {...phase, 'stage': 'personal_reset'};
                  await _personal(guard, d, 'W', (tx) async {
                    await LocalDbService._clearPersonalReportTables(
                      tx,
                      kakao,
                      keepAccountPhase: true,
                    );
                    await tx.delete(
                      'sync_meta',
                      where: 'key=?',
                      whereArgs: ['watchlist'],
                    );
                    await _meta(
                      tx,
                      LocalDbService.officialChangePendingKey,
                      'true',
                    );
                    await _meta(
                      tx,
                      LocalDbService.officialChangePhaseKey,
                      jsonEncode(phase),
                    );
                  });
                  LocalDbService._invalidateProjectRowsCache();
                }
                if (phase['stage'] != 'personal_reset') {
                  throw const AccountChangeFailure('unknown_phase');
                }
                // Do not wipe newly introduced data just because an old marker exists.
                if (!await _resetIsEmpty(d)) {
                  throw const AccountChangeFailure('recovery_data_changed');
                }
                await guard.check();
                phase = {...phase, 'stage': 'completed'};
                await _personal(guard, d, 'F', (tx) async {
                  await _meta(tx, LocalDbService.officialRestartKey, 'true');
                  await _meta(
                    tx,
                    LocalDbService.officialChangePhaseKey,
                    jsonEncode(phase),
                  );
                  await tx.delete(
                    'sync_meta',
                    where: 'key=?',
                    whereArgs: [LocalDbService.officialChangePendingKey],
                  );
                });
                await guard.check();
                await prefs.remove(AppPrefsKeys.communityOwnerQuarantined);
                await guard.check();
                await AccountRecoveryFiles.removeCompleted(
                  File(phase['backup'] as String),
                  rootOverride: privateRoot,
                );
                return true;
              } finally {
                // F may commit before its fence-completion ACK fails. Delete
                // only our proven terminal private copy, even on that path.
                try {
                  final opened = openedForCleanup;
                  final expected =
                      privateBackup?.path ?? initialPhase?['backup'];
                  if (opened != null &&
                      opened.isOpen &&
                      expected != null &&
                      File(opened.path).absolute.path ==
                          File(path).absolute.path) {
                    final latest = await _phase(database: opened);
                    if (latest?['stage'] == 'completed' &&
                        latest?['backup'] == expected &&
                        await _readMeta(
                              opened,
                              LocalDbService.officialRestartKey,
                            ) ==
                            'true' &&
                        await _readMeta(
                              opened,
                              LocalDbService.officialChangePendingKey,
                            ) ==
                            null) {
                      await AccountRecoveryFiles.removeCompleted(
                        File(expected as String),
                        rootOverride: privateRoot,
                      );
                    }
                  }
                } catch (_) {
                  /* Unproven terminal state: preserve recovery data. */
                }
                await LocalDbService.closeDb();
              }
              });
          return _scopedEffect(
            sharedMode: sharedMode,
            guard: guard,
            digest: target,
            effect: runEffect,
          );
        },
        null,
        openStore: preserveLocalScope ? () async => probeStore : null,
        refreshScope: refresh,
        checkMemory: memory,
        heartbeatInterval: LocalDbService.accountChangeHeartbeatInterval,
      );
      if (result == null) {
        throw DbBusyException(
          SyncOperationAdmission.busyMessage(
            await SyncOperationAdmission.busyRemaining(),
          ),
        );
      }
      return result;
    } finally {
      await recoveryAttempt?.close();
    }
  }

  static bool _sharingSessionRetired(CommunityAuthService auth) {
    final phase = auth.state.value.phase;
    return phase == CommunityAccountPhase.reauthRequired ||
        phase == CommunityAccountPhase.disconnected;
  }

  /// 공유 모드에서는 기존 officialScope로 효과를 실행한다. 로컬 revocation
  /// 모드에서는 fence를 먼저 commit한 뒤 효과를 직접 실행한다. fence가
  /// admission·세대 검사를 대신하지는 않으므로 guard 검사는 그대로 둔다.
  static Future<T> _scopedEffect<T>({
    required bool sharedMode,
    required AccountChangeGuard guard,
    required String digest,
    required Future<T> Function() effect,
  }) {
    if (!sharedMode) return effect();
    final auth = CommunityAuthService.instance;
    final transitions = auth.sessionTransitions;
    if (transitions == null) {
      throw const AuthFenceWait('transition_provider_unavailable');
    }
    return transitions.officialScope(
      guard,
      digest,
      readSession: auth.externalAuthSession,
      effect: effect,
    );
  }

  /// SharedScopeAssessment 읽기 전 personal phase 증거(판정용).
  /// 손상은 throw한다. 호출자(readLocal)가 unreadable로 바꾼다.
  static Future<Map<String, dynamic>?> phaseForEvidence() => _phase();

  static String _dispositionName(RemoteBindingDisposition value) =>
      switch (value) {
        RemoteBindingDisposition.notApplicable => 'not_applicable',
        RemoteBindingDisposition.pending => 'pending',
        RemoteBindingDisposition.confirmed => 'confirmed',
      };

  static RemoteBindingDisposition _dispositionFromName(Object? value) =>
      switch (value) {
        'not_applicable' => RemoteBindingDisposition.notApplicable,
        'pending' => RemoteBindingDisposition.pending,
        'confirmed' => RemoteBindingDisposition.confirmed,
        _ => throw const FormatException('remote_disposition'),
      };

  /// 이 변경의 revocation이 이미 commit됐으면 그 처분을 돌려준다.
  /// 기록(changeId·target)과 personal 증거가 모두 우리 것이어야 한다.
  /// 하나라도 다르면 null(새로 fence한다). 손상은 null로 돌리고 fence가
  /// wait로 닫는다.
  static Future<RemoteBindingDisposition?> _revocationCommitted(
    CommunityStore store,
    SharedScopeAssessment attempt,
    String fenceChangeId,
    String target,
  ) async {
    try {
      final raw = await store.meta(sharedScopeChangeRecordKey);
      if (raw == null) return null;
      final record = jsonDecode(raw) as Map;
      if (record['v'] != 1 ||
          record['target_digest'] != target ||
          record['change_id'] != fenceChangeId) {
        return null;
      }
      if (attempt.local?.personalChangeId != fenceChangeId ||
          attempt.local?.personalTargetDigest != target) {
        return null;
      }
      return _dispositionFromName(record['remote_disposition']);
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _readMeta(
    DatabaseExecutor database,
    String key,
  ) async {
    final rows = await database.query(
      'sync_meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [key],
    );
    return rows.isEmpty ? null : rows.single['value'] as String?;
  }

  static Future<Map<String, dynamic>?> _phase({
    DatabaseExecutor? database,
  }) async {
    final raw = database == null
        ? await LocalDbService.getMeta(LocalDbService.officialChangePhaseKey)
        : await _readMeta(database, LocalDbService.officialChangePhaseKey);
    return _parsePhase(raw);
  }

  static Map<String, dynamic>? _parsePhase(String? raw) {
    if (raw == null) return null;
    try {
      final p = (jsonDecode(raw) as Map).cast<String, dynamic>();
      if (p['v'] != 1 ||
          !const {
            'prepared',
            'central_released',
            'local_revoked',
            'personal_reset',
            'completed',
          }.contains(p['stage']) ||
          (p['stage'] == 'local_revoked' &&
              !const [
                'not_applicable',
                'pending',
                'confirmed',
              ].contains(p['remote_disposition'])) ||
          (p.containsKey('auth_owner_id') &&
              p['auth_owner_id'] != null &&
              (p['auth_owner_id'] is! String ||
                  (p['auth_owner_id'] as String).isEmpty)) ||
          !const [
            'owner',
            'fingerprint',
            'connected_at',
            'target',
            'operation_id',
            'receipt_key',
            'receipt_owner',
            'receipt_generation',
            'backup',
            'from_dataset',
            'to_dataset',
          ].every((k) => p[k] is String && (p[k] as String).isNotEmpty)) {
        throw const FormatException();
      }
      return p;
    } catch (_) {
      throw const AccountChangeFailure('unknown_phase');
    }
  }

  static const _recoveryContextScopeColumns = {
    'dataset_key',
    'connection_id',
    'consent_grant_id',
    'contributor_fingerprint',
    'writer_epoch',
    'policy_version',
    'consent_text_sha256',
    'source_app',
    'source_mode',
    'verified_at',
  };

  static const _recoveryContextColumns = {
    'id',
    'state',
    'inactive_reason',
    ..._recoveryContextScopeColumns,
  };

  /// Narrow inactive-context equivalence for interrupted recovery (Opus C1):
  /// `deactivateContext` only changes `state` and `inactive_reason`, so without
  /// a closed reason list we accept only `state == 'inactive'` with `id == 1`,
  /// valid context columns, and all 10 scope columns byte-identical (`null`
  /// when `expected == null`). Downgrade `active -> inactive` is allowed ONLY
  /// for `beforeRotation && stage == 'prepared'`.
  static bool _recoveryContextMatches(
    Map<String, Object?>? expected,
    Map<String, Object?>? actual, {
    required bool allowActiveToInactive,
  }) {
    if (mapEquals(expected, actual)) return true;
    if (actual == null ||
        actual['id'] is! int ||
        actual['id'] != 1 ||
        actual['state'] != 'inactive' ||
        !actual.keys.every(_recoveryContextColumns.contains)) {
      return false;
    }
    if (expected == null) {
      return _recoveryContextScopeColumns.every((col) => actual[col] == null);
    }
    final expectedState = expected['state'];
    if (expectedState != 'inactive' &&
        !(allowActiveToInactive && expectedState == 'active')) {
      return false;
    }
    return _recoveryContextScopeColumns.every(
      (col) => actual[col] == expected[col],
    );
  }

  static Future<void> _verifyRecovery(
    AccountChangeGuard guard,
    Map<String, dynamic> p,
  ) async {
    await guard.check();
    final context = await guard.store.db.query('context', where: 'id=1');
    final currentContext = context.isEmpty ? null : context.single;
    final beforeRotation =
        guard.datasetId == p['from_dataset'] &&
        const {'prepared', 'central_released', 'local_revoked'}.contains(
          p['stage'],
        );
    if (beforeRotation &&
        _recoveryContextMatches(
          (p['context_before'] as Map?)?.cast<String, Object?>(),
          currentContext,
          allowActiveToInactive: p['stage'] == 'prepared',
        )) {
      return;
    }
    if (!beforeRotation && guard.datasetId != p['to_dataset']) {
      throw const AccountChangeFailure('recovery_dataset');
    }
    try {
      final raw = await guard.store.meta(p['receipt_key'] as String);
      final receipt = jsonDecode(raw!) as Map;
      final effect = (receipt['effects'] as List).last as Map;
      if (receipt['v'] != 1 ||
          receipt['operation_id'] != p['operation_id'] ||
          receipt['owner'] != p['receipt_owner'] ||
          receipt['generation'] != p['receipt_generation'] ||
          !(beforeRotation
                  ? const {'deactivated', 'connection_cleared'}
                  : const {'dataset_rotated'})
              .contains(effect['effect']) ||
          effect['after_dataset'] != guard.datasetId ||
          !_recoveryContextMatches(
            (effect['after'] as Map?)?.cast<String, Object?>(),
            currentContext,
            allowActiveToInactive: false,
          )) {
        throw const FormatException();
      }
    } catch (_) {
      throw const AccountChangeFailure('recovery_receipt');
    }
  }

  static Future<bool> _resetIsEmpty(Database db) async {
    final tables = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
    );
    final virtual = (await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND sql LIKE 'CREATE VIRTUAL TABLE%'",
    )).map((r) => r['name'] as String).toList();
    for (final row in tables) {
      final name = row['name'] as String;
      if (virtual.any((v) => name != v && name.startsWith('${v}_'))) {
        continue;
      }
      if (const {
        'geocode_cache',
        'android_metadata',
        'sync_meta',
      }.contains(name)) {
        continue;
      }
      final quoted = name.replaceAll('"', '""');
      if (Sqflite.firstIntValue(
            await db.rawQuery('SELECT COUNT(*) FROM "$quoted"'),
          ) !=
          0) {
        return false;
      }
    }
    final extra = await db.query(
      'sync_meta',
      where: 'key NOT IN (?, ?, ?)',
      whereArgs: [
        LocalDbService.kakaoMemberMetaKey,
        LocalDbService.officialChangePendingKey,
        LocalDbService.officialChangePhaseKey,
      ],
      limit: 1,
    );
    return extra.isEmpty;
  }

  static Future<void> _meta(Transaction tx, String key, String value) async {
    await tx.insert('sync_meta', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> _recordOwner(
    Transaction tx,
    String kakao,
    bool requestRestart,
  ) async {
    await _meta(tx, LocalDbService.kakaoMemberMetaKey, kakao);
    if (requestRestart) {
      await _meta(tx, LocalDbService.officialRestartKey, 'true');
    }
  }

  static Future<void> _personal(
    AccountChangeGuard g,
    Database d,
    String step,
    Future<void> Function(Transaction personalTx) body, {
    Future<void> Function(Transaction)? validate,
  }) => g.write(step, (communityTx) async {
    await validate?.call(communityTx);
    await d.transaction((personalTx) async {
      await body(personalTx);
      await g.check(communityTx: communityTx); // Never pass personalTx here.
    });
  });

  static Future<void> _save(
    AccountChangeGuard g,
    Database d,
    String step,
    Map<String, dynamic> phase, {
    required bool pending,
  }) => _personal(g, d, step, (tx) async {
    await _meta(tx, LocalDbService.officialChangePhaseKey, jsonEncode(phase));
    if (pending) {
      await _meta(tx, LocalDbService.officialChangePendingKey, 'true');
    }
  });
}
