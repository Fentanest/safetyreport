part of 'official_account_reconfirmation.dart';

Future<OfficialAccountChangeCompletion?> _readOfficialCompletion(
  String shared,
) async {
  if (!await File(shared).exists()) return null;
  final db = await openAppDatabase(
    shared,
    readOnly: true,
    singleInstance: false,
  );
  try {
    final raw = await CommunityStore.attached(
      db,
    ).meta(officialAccountChangeCompletionKey);
    return raw == null ? null : OfficialAccountChangeCompletion.parse(raw);
  } finally {
    await db.close();
  }
}

final class _OfficialCleanupFiles {
  const _OfficialCleanupFiles(
    this.personal,
    this.shared,
    this.sharedIdentity,
    this.current,
  );

  _OfficialCleanupFiles.before(_PendingOfficialChangeCandidate candidate)
    : this(
        candidate.personal,
        candidate.shared,
        candidate.intake.sharedIdentity,
        candidate.filesCurrent,
      );

  final String personal, shared, sharedIdentity;
  final Future<bool> Function() current;
}

extension FinishOfficialAccountChangeFlow on OfficialAccountReconfirmation {
  /// This application only sends a previously reviewed request after the
  /// explicit deletion confirmation. An already-completed receipt applies
  /// locally with no second server mutation.
  Future<bool> finishOfficialChange(
    PendingOfficialChangeReview review, {
    required bool Function() viewCurrent,
    required bool confirmed,
  }) async {
    final verdict = review.result;
    if (!(verdict is AccountChangeReady && confirmed ||
            verdict is AccountChangeAlreadyCompleted) ||
        OfficialAccountReconfirmation._confirming != null ||
        !viewCurrent()) {
      return false;
    }
    final done = Completer<void>();
    OfficialAccountReconfirmation._confirming = done.future;
    try {
      final candidate = review._candidate;
      final auth = CommunityAuthService.configuredProvider;
      if (auth == null || !await review._authenticated()) return false;
      bool current() => candidate.current() && viewCurrent();
      final prepared = await _prepareOfficialCleanup(
        review,
        auth: auth,
        current: current,
      );
      if (prepared == null || !current()) return false;
      final verdictReceipt = switch (verdict) {
        AccountChangeAlreadyCompleted(:final receipt) => receipt,
        AccountChangeReady() => await _withExistingCloud(
          candidate.personal,
          candidate.shared,
          candidate.intake.sharedIdentity,
          auth,
          (actual) => auth.finishPendingOfficialChange(
            intake: candidate.intake,
            verdict: verdict,
            progress: prepared,
            current: () async {
              if (!current() || !await review._authenticated()) return false;
              final fresh = await _pendingOfficialCandidate();
              final retained = await _readOfficialCompletion(candidate.shared);
              return fresh != null &&
                  candidate.matches(fresh) &&
                  retained?.encoded == prepared.encoded &&
                  await auth.readOfficialChangeConnectionDigest(
                        prepared.request,
                      ) ==
                      prepared.source['secret'];
            },
            onActualRequest: actual,
          ),
        ),
        _ => throw const AuthFenceWait('account_change_stale'),
      };
      if (!current() || !await review._authenticated()) return false;
      final applied = await prepared.applied(verdictReceipt);
      final installed = await _applyOfficialCleanup(
        review,
        prepared: prepared,
        applied: applied,
        current: current,
      );
      if (!installed) return false;
      return await _resumeOfficialCleanup(
        _OfficialCleanupFiles.before(candidate),
        applied,
        auth: auth,
      );
    } finally {
      OfficialAccountReconfirmation._confirming = null;
      done.complete();
    }
  }

  Future<bool> resumeFinishedOfficialChange() async {
    final auth = CommunityAuthService.configuredProvider;
    if (!_isAndroid || !_standalone || auth == null) return false;
    final shared = await CreationScopeRecord.canonicalizeOwnerDb(
      p.join(await getDatabasesPath(), communityStoreFileName),
    );
    final progress = await _readOfficialCompletion(shared);
    if (progress == null ||
        progress.phase == OfficialAccountCompletionPhase.prepared ||
        !await progress.verify()) {
      return false;
    }
    final personal = await CreationScopeRecord.canonicalizeOwnerDb(
      _reader.personalDbPath ?? await LocalDbService.getDbPath(),
    );
    final user = provider.standaloneUsername;
    final configuration = provider.accountConfigEpoch;
    final credentials = StandaloneAuthService.credentialGeneration;
    final sharedIdentity = await DatabaseFiles.identity(File(shared));
    final personalIdentity = await DatabaseFiles.identity(File(personal));
    final install = await InstallationIdentityPort.inspectExisting();
    final source = progress.source;
    if (install is! InstallationIdentityPresent ||
        install.installId != source['installation'] ||
        datasetKeyForOfficialId(user) != progress.currentDataset ||
        reconfirmationFilesDigest(
              install.installId,
              personal,
              personalIdentity,
              shared,
              sharedIdentity,
            ) !=
            source['files']) {
      return false;
    }
    final pin = source['database'] == null
        ? await reconfirmationChannel.invokeMethod<String>(
            'readReconfirmationOriginPin',
          )
        : reconfirmationDigest('account_change_bound_store', [
            install.installId,
            source['database'],
            shared,
            sharedIdentity,
          ]);
    if (pin != source['pin']) return false;
    Future<bool> current() async {
      final login = await auth.readExistingAccountChangeLogin();
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      return _standalone &&
          provider.standaloneUsername == user &&
          configuration == provider.accountConfigEpoch &&
          credentials == StandaloneAuthService.credentialGeneration &&
          identical(auth, CommunityAuthService.configuredProvider) &&
          login != null &&
          SameAccountResolution.loginDigest(login) == source['session'] &&
          await _reader.hasSettledPersonalAccountChange(
            personal,
            shared,
            login.member,
          ) &&
          await DatabaseFiles.identity(File(personal)) == personalIdentity &&
          await DatabaseFiles.identity(File(shared)) == sharedIdentity &&
          prefs.get('native_config_generation') == source['configuration'] &&
          reconfirmationDigest(
                'same_account_official_epoch',
                prefs.get(AppPrefsKeys.officialSessionEpoch),
              ) ==
              source['official_epoch'];
    }

    if (!await current()) return false;
    final login = await auth.readExistingAccountChangeLogin();
    if (login == null) return false;
    final db = await openAppDatabase(
      shared,
      readOnly: true,
      singleInstance: false,
    );
    try {
      if (!await progress.matchesAppliedSql(
        CommunityStore.attached(db),
        db,
        login,
        beforeFirstBinding:
            progress.phase == OfficialAccountCompletionPhase.applied ||
            login.tag == null,
      )) {
        return false;
      }
    } finally {
      await db.close();
    }
    if (progress.phase == OfficialAccountCompletionPhase.applied) {
      if (!await _resumeOfficialCleanup(
        _OfficialCleanupFiles(personal, shared, sharedIdentity, current),
        progress,
        auth: auth,
      )) {
        return false;
      }
    }
    await auth.load();
    return true;
  }

  Future<T> _protectOfficialCleanup<T>(
    _OfficialCleanupFiles files,
    Future<T> Function(CommunityStore, PrivateFileHold) operation,
  ) async {
    final record = await CreationScopeRecord.fileFor(
      files.shared,
      scopeRoot: _scopeRoot,
    );
    await PrivateFiles.ensureDirectory(record.parent);
    final hold = await PrivateFiles.holdExclusiveLock(
      creationScopeLockFile(record),
    );
    try {
      return await AuthSessionWriterLatch().run(
        () => LocalDbService.withStorageExchange(
          files.personal,
          () => CommunityStore.withFileExchange(files.shared, () async {
            if (!await files.current()) {
              throw const AuthFenceWait('account_change_stale');
            }
            final db = await _openExisting(files.shared, files.sharedIdentity);
            try {
              return await operation(CommunityStore.attached(db), hold);
            } finally {
              await db.close();
            }
          }, waitForDrain: false),
          waitForDrain: false,
        ),
      );
    } finally {
      await hold.release();
    }
  }

  Future<OfficialAccountChangeCompletion?> _prepareOfficialCleanup(
    PendingOfficialChangeReview review, {
    required CommunityAuthService auth,
    required bool Function() current,
  }) => _protectOfficialCleanup(
    _OfficialCleanupFiles.before(review._candidate),
    (store, hold) async {
      final before = review._candidate;
      final live = await _pendingOfficialCandidate();
      if (live == null ||
          !before.matches(live) ||
          !current() ||
          !await review._authenticated()) {
        return null;
      }
      final intake = live.intake;
      final request = intake.source.request(
        review.operationId,
        datasetKeyForOfficialId(live.username),
      );
      if (!request.allPrevious) return null;
      final secret = await auth.readOfficialChangeConnectionDigest(request);
      final rows = await _oldOfficialJournal(store.db, intake, request);
      final oldCapture = await store.meta(localCaptureOriginMetaKey);
      if (!_canRetireCapture(oldCapture, intake)) {
        throw const PendingAccountChangeRejected(
          PendingAccountChangeFailure.invalid,
        );
      }
      final confirmation = await store.meta(firstShareConfirmationKey);
      // A distinct active capture intent may belong to a different account.
      // Its writer and recovery path must finish independently.
      if (confirmation != null) {
        throw const PendingAccountChangeRejected(
          PendingAccountChangeFailure.invalid,
        );
      }
      final authority = intake.database == null
          ? null
          : await AuthCommitFence(
              store: store,
              dbUuid: intake.database!,
            ).readAuthority();
      final source = {
        'target': intake.source.targetDigest,
        'session': SameAccountResolution.loginDigest(intake.login),
        'installation': live.installation,
        'pin': live.pin,
        'files': reconfirmationFilesDigest(
          live.installation,
          live.personal,
          intake.personalIdentity,
          live.shared,
          intake.sharedIdentity,
        ),
        'database': intake.database,
        'configuration': intake.config,
        'official_epoch': intake.officialEpoch,
        'login_generation': authority?.generation,
        'work': intake.work,
        'source': intake.sourceGeneration,
        'denial': intake.denial,
        'prefs_denial': intake.accessRevision,
        'denial_reason': intake.denialReason,
        'capture': _captureDigest(oldCapture),
        'capture_revision': await readStoredRevocationRevision(store.db),
        'secret': secret,
        'journal': rows,
        'context': reconfirmationDigest(
          'official_change_context',
          intake.source.context,
        ),
      };
      final existing = await store.meta(officialAccountChangeCompletionKey);
      final OfficialAccountChangeCompletion prepared;
      if (existing != null) {
        final previous = OfficialAccountChangeCompletion.parse(existing);
        if (previous.pendingDigest == request.pendingDigest) {
          if (previous.operationId != request.operationId ||
              previous.phase != OfficialAccountCompletionPhase.prepared ||
              controlV2Canonical(previous.source) !=
                  controlV2Canonical(source) ||
              !await previous.verify()) {
            throw const AuthFenceWait('account_change_stale');
          }
          final verdict = review.result;
          prepared =
              verdict is AccountChangeReady &&
                  !previous.matchesConfirmation(verdict)
              ? await OfficialAccountChangeCompletion.sealPrepared(
                  request: request,
                  changeId: intake.source.changeId,
                  before: previous.oldLocal,
                  after: previous.newLocal,
                  source: source,
                  verdict: verdict,
                )
              : previous;
        } else {
          if (previous.phase != OfficialAccountCompletionPhase.completed ||
              !await previous.verify()) {
            throw const AuthFenceWait('account_change_stale');
          }
          prepared = await _sealNewOfficialCleanup(
            request,
            intake,
            source,
            review.result,
          );
        }
      } else {
        prepared = await _sealNewOfficialCleanup(
          request,
          intake,
          source,
          review.result,
        );
      }
      await hold.verify();
      return store.transaction((tx) async {
        if (!current() ||
            !await _originalOfficialSql(store, tx, prepared, intake) ||
            await store.meta(officialAccountChangeCompletionKey, tx) !=
                existing) {
          return null;
        }
        if (prepared.encoded != existing) {
          await store.setMeta(
            officialAccountChangeCompletionKey,
            prepared.encoded,
            tx,
          );
          if (!current()) throw const AuthFenceWait('account_change_stale');
        }
        return prepared;
      });
    },
  );

  Future<bool> _applyOfficialCleanup(
    PendingOfficialChangeReview review, {
    required OfficialAccountChangeCompletion prepared,
    required OfficialAccountChangeCompletion applied,
    required bool Function() current,
  }) => _protectOfficialCleanup(
    _OfficialCleanupFiles.before(review._candidate),
    (store, hold) async {
      final live = await _pendingOfficialCandidate();
      if (live == null ||
          !review._candidate.matches(live) ||
          !current() ||
          !await review._authenticated() ||
          !await applied.verify()) {
        return false;
      }
      final scopes = prepared.request.previous
          .map((scope) => scope.datasetKey)
          .toSet();
      final intake = live.intake;
      await hold.verify();
      return store.transaction((tx) async {
        if (await store.meta(officialAccountChangeCompletionKey, tx) !=
                prepared.encoded ||
            !await _originalOfficialSql(store, tx, prepared, intake) ||
            !current()) {
          return false;
        }
        await applyPreviousOfficialAccountDeletionIn(
          tx,
          project: intake.login.project,
          ownerFingerprint: normalContributor(intake.login.owner),
          localDataset: prepared.oldLocal,
          previousDatasets: scopes,
        );
        await store.rotateDataset(
          'official_account_change',
          newDatasetId: prepared.newLocal,
          executor: tx,
        );
        final currentCapture = await store.meta(localCaptureOriginMetaKey, tx);
        if (currentCapture != null) {
          await writeSharingRevocationIn(
            store,
            tx,
            (prepared.source['capture_revision'] as int) + 1,
            DateTime.now(),
          );
        }
        await tx.update('context', {
          'state': 'inactive',
          'inactive_reason': 'official_account_change',
          for (final key in contextFields) key: null,
          'verified_at': null,
        }, where: 'id=1');
        final next = int.parse(intake.denial) + 1;
        await store.setMeta('access_denial_revision_v1', '$next', tx);
        await tx.delete(
          'meta',
          where: 'key=?',
          whereArgs: ['access_explicit_denial_v1'],
        );
        await store.setMeta(
          officialAccountChangeCompletionKey,
          applied.encoded,
          tx,
        );
        if (!current()) throw const AuthFenceWait('account_change_stale');
        return true;
      });
    },
  );

  Future<void> _reviewPreviousOfficialHistory(
    _PendingOfficialChangeCandidate candidate,
    String operationId,
    CommunityAuthService auth,
  ) async {
    final db = await openAppDatabase(
      candidate.shared,
      readOnly: true,
      singleInstance: false,
    );
    try {
      final intake = candidate.intake;
      final request = intake.source.request(
        operationId,
        datasetKeyForOfficialId(candidate.username),
      );
      const invalid = PendingAccountChangeRejected(
        PendingAccountChangeFailure.invalid,
      );
      if (!request.allPrevious ||
          !_canRetireCapture(
            await CommunityStore.attached(db).meta(localCaptureOriginMetaKey),
            intake,
          )) {
        throw invalid;
      }
      try {
        await auth.readOfficialChangeConnectionDigest(request);
        await _oldOfficialJournal(db, intake, request);
      } on AuthFenceWait {
        throw invalid;
      } on FormatException {
        throw invalid;
      }
    } finally {
      await db.close();
    }
  }

  Future<bool> _resumeOfficialCleanup(
    _OfficialCleanupFiles files,
    OfficialAccountChangeCompletion progress, {
    required CommunityAuthService auth,
  }) => _protectOfficialCleanup(files, (store, hold) async {
    final transfer = await const MainProcessTransferEvidence().read(
      files.shared,
    );
    if (transfer.judgment != LegacyTransferJudgment.notTransferred ||
        transfer.quarantine is! NoQuarantineManifest) {
      return false;
    }
    final complete = await progress.completed();
    final login = await auth.readExistingAccountChangeLogin();
    if (login == null ||
        SameAccountResolution.loginDigest(login) !=
            progress.source['session']) {
      return false;
    }
    Future<bool> current(DatabaseExecutor db) async =>
        await files.current() &&
        await _reader.hasSettledPersonalAccountChange(
          files.personal,
          files.shared,
          login.member,
        ) &&
        await store.meta(officialAccountChangeCompletionKey, db) ==
            progress.encoded &&
        await store.meta('local_dataset_id', db) == progress.newLocal &&
        await store.meta('access_denial_revision_v1', db) ==
            '${int.parse(progress.source['denial'] as String) + 1}' &&
        await store.meta('access_explicit_denial_v1', db) == null &&
        await store.meta('revoke_pending', db) == null &&
        await progress.matchesAppliedSql(
          store,
          db,
          login,
          beforeFirstBinding: true,
        );
    await hold.verify();
    if (!await current(store.db)) return false;
    await auth.removeCompletedOfficialChangeSecret(
      progress,
      current: () => current(store.db),
    );
    return store.transaction((tx) async {
      if (!await current(tx)) return false;
      await store.setMeta(
        officialAccountChangeCompletionKey,
        complete.encoded,
        tx,
      );
      return true;
    });
  });
}

Future<OfficialAccountChangeCompletion> _sealNewOfficialCleanup(
  AccountChangeRequest request,
  PendingAccountChangeIntake intake,
  Map<String, Object?> source,
  AccountChangeCheck verdict,
) => OfficialAccountChangeCompletion.sealPrepared(
  request: request,
  changeId: intake.source.changeId,
  before: intake.source.localDataset,
  after: newUuidV4(),
  source: source,
  verdict: verdict,
);

String? _captureDigest(String? raw) =>
    raw == null ? null : reconfirmationDigest('official_change_capture', raw);

bool _canRetireCapture(String? raw, PendingAccountChangeIntake intake) =>
    canRetireCapture(
      raw,
      owner: intake.login.owner,
      localDataset: intake.source.localDataset,
      observations: [
        for (final observed in intake.source.observations)
          (
            datasetKey: observed.pair.datasetKey,
            grantId: observed.grantId,
            connectionId: observed.pair.connectionId,
            epoch: observed.epoch,
          ),
      ],
    );

/// The capture retirement guard without its private intake argument. Production
/// uses the same comparisons through [_canRetireCapture]; the test seam only
/// makes the strict writer match reachable without a host account-change flow.
@visibleForTesting
bool canRetireCapture(
  String? raw, {
  required String owner,
  required String localDataset,
  required Iterable<
    ({String datasetKey, String grantId, String connectionId, int epoch})
  >
  observations,
}) {
  if (raw == null) return true;
  final capture = LocalCaptureOrigin.tryParse(jsonDecode(raw));
  return capture?.isKnownGrant == true &&
      capture?.ownerId == owner &&
      capture?.localDatasetId == localDataset &&
      observations.any(
        (observed) =>
            observed.datasetKey == capture?.datasetKey &&
            observed.grantId == capture?.consentGrantId &&
            (capture?.connectionId == null ||
                (capture?.connectionId == observed.connectionId &&
                    capture?.writerEpoch == observed.epoch)),
      );
}

Future<String> _oldOfficialJournal(
  DatabaseExecutor db,
  PendingAccountChangeIntake intake,
  AccountChangeRequest request,
) async {
  final rows = await db.rawQuery(
    'SELECT rowid AS source_rowid, project_namespace, contributor_fingerprint, '
    'dataset_key, connection_id, writer_epoch, consent_grant_id, event_id, source_revision '
    'FROM source_journal WHERE local_dataset_id=? ORDER BY rowid',
    [intake.source.localDataset],
  );
  final known = request.previous.map((scope) => scope.datasetKey).toSet();
  final affected = <Map<String, Object?>>[];
  for (final row in rows) {
    if (row['project_namespace'] != intake.login.project ||
        row['contributor_fingerprint'] !=
            normalContributor(intake.login.owner)) {
      throw const AuthFenceWait('account_change_history_unverified');
    }
    if (row['dataset_key'] == request.currentDataset) {
      // A rotation would park already current observations in the old local
      // dataset. Keep the old and current work until their effects are known.
      throw const AuthFenceWait('account_change_history_unverified');
    }
    if (!known.contains(row['dataset_key']) ||
        !intake.source.observations.any(
          (observation) =>
              observation.pair.connectionId == row['connection_id'] &&
              observation.pair.datasetKey == row['dataset_key'] &&
              observation.grantId == row['consent_grant_id'] &&
              observation.epoch == row['writer_epoch'],
        )) {
      throw const AuthFenceWait('account_change_history_unverified');
    }
    affected.add(row);
  }
  if (affected.isEmpty) {
    throw const AuthFenceWait('account_change_history_unverified');
  }
  return reconfirmationDigest('official_change_old_journal', affected);
}

Future<bool> _originalOfficialSql(
  CommunityStore store,
  Transaction tx,
  OfficialAccountChangeCompletion progress,
  PendingAccountChangeIntake intake,
) async {
  final source = progress.source;
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  if (prefs.get('native_config_generation') != source['configuration'] ||
      prefs.get('community_access_revision_v1') != source['prefs_denial'] ||
      reconfirmationDigest(
            'same_account_official_epoch',
            prefs.get(AppPrefsKeys.officialSessionEpoch),
          ) !=
          source['official_epoch']) {
    return false;
  }
  return await progress.matchesFence(store, tx) &&
      await store.meta('db_incarnation', tx) == source['database'] &&
      await store.meta('work_generation', tx) == source['work'] &&
      await store.meta('source_generation', tx) == source['source'] &&
      await store.meta('local_dataset_id', tx) == progress.oldLocal &&
      await store.meta('access_denial_revision_v1', tx) == source['denial'] &&
      int.parse(source['denial'] as String) < authGenerationMax &&
      await store.meta('access_explicit_denial_v1', tx) ==
          source['denial_reason'] &&
      await store.meta('revoke_pending', tx) == null &&
      await store.meta(firstShareConfirmationKey, tx) == null &&
      (await tx.query(
        'meta',
        where: "key GLOB 'deletion_pending:*'",
        limit: 1,
      )).isEmpty &&
      reconfirmationDigest(
            'official_change_context',
            await store.context(tx),
          ) ==
          source['context'] &&
      _captureDigest(await store.meta(localCaptureOriginMetaKey, tx)) ==
          source['capture'] &&
      await _oldOfficialJournal(tx, intake, progress.request) ==
          source['journal'];
}
