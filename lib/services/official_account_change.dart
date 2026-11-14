part of 'local_db_service.dart';

/// P/C/R/W/F recovery spans two databases. Personal markers stay durable when
/// an outer community fence fails after a personal commit. No cross-file atomic
/// commit or secure-storage atomicity is claimed.
class _OfficialAccountChange {
  static Future<bool> run({
    required bool resetRequired,
    required String targetUsername,
    required bool allowCompletedRecovery,
    required bool requestRestart,
    Future<bool> Function()? confirmReset,
    Future<bool> Function()? remoteResetRequired,
    void Function()? checkMemoryScope,
    Future<void> Function({AccountChangeGuard? guard})? releaseBinding,
  }) async {
    if (targetUsername.trim().isEmpty) {
      throw ForeignDatabaseException('안전신문고 로그인 계정을 확인하지 못했어요.');
    }
    if (SyncOperationAdmission.hasOwner) {
      throw DbBusyException(SyncOperationAdmission.busyMessage(null));
    }
    // 대조 규칙은 [LocalDbService.requireLocalOwnerForChange]에 있다.
    // 로컬 주인(직접 번호 + 폰 DB 표식)이 기준이고, 206 세션은 있을 때만 대조한다.
    // 경로는 여기서 한 번만 정한다. 도중에 세션이 생기거나 없어지면 refresh가 버린다.
    final (:kakao, :identity, :localOnly, :snapshot) =
        await LocalDbService.requireLocalOwnerForChange();
    final sessionAtGate = localOnly
        ? null
        : identity;
    if (!localOnly) {
      // Retry a failed startup installation before admission/native protection.
      // Installation must not wait for its own account-change unit to drain.
      // 연동 안 한 폰의 로컬 변경은 native 설치에 묶지 않는다(206 요청 0).
      await AuthProductLifecycle.ensureInstalled();
    }
    final auth = CommunityAuthService.instance;
    final authState = auth.state.value;
    final authRevision = auth.accountIdentityRevision;
    final path = await LocalDbService.getDbPath();
    final target = crypto.sha256
        .convert(utf8.encode(targetUsername.trim().toLowerCase()))
        .toString();
    void memory() {
      if (!identical(authState, auth.state.value) ||
          auth.accountIdentityRevision != authRevision) {
        throw const AccountChangeFailure('auth_changed');
      }
      checkMemoryScope?.call();
    }

    Future<void> refresh() async {
      memory();
      // 게이트 시점과 같은 기준으로 대조한다. 세션 출현·소실과 로컬 주인
      // 변경(재확인 포함, A→B→A 되돌림 포함)이 있으면 진행을 버린다.
      // 읽기 실패를 다른 모드로 바꾸지 않는다(없으면 그대로 없음).
      final sessionNow = await LocalDbService.accountChangeIdentity();
      final snapshotNow = await LocalDbService.assessLocalOwner();
      final sessionSame = sessionNow == null
          ? sessionAtGate == null
          : sessionNow == sessionAtGate;
      if (!sessionSame ||
          snapshotNow != snapshot ||
          await LocalDbService.getDbPath() != path) {
        throw const AccountChangeFailure('identity_changed');
      }
      memory();
    }

    // 원격 binding 변경은 공유가 켜져 있을 때의 별도 의무다.
    // 세션 없는 로컬 변경은 서버에 묻지 않고 끝까지 간다.
    final remote = localOnly
        ? false
        : await remoteResetRequired?.call() ?? false;
    await refresh();
    final initialPending = await LocalDbService.getMeta(
      LocalDbService.officialChangePendingKey,
    );
    final initialPhase = await _phase();
    if (initialPhase != null &&
        ExportStorageAccess.isAndroid &&
        (initialPhase['backup'] as String).startsWith('/storage/') &&
        await ExportStorageAccess.sdk() <= 28) {
      if (!await ExportStorageAccess.ensure(
        context: ExportStorageAccess.accountInteractionContext?.call(),
      )) {
        throw const AccountChangeFailure('backup_permission');
      }
    }
    final existingRecovery =
        initialPending != null ||
        (allowCompletedRecovery &&
            initialPhase?['stage'] == 'completed' &&
            initialPhase?['target'] == target);
    final needsPreparation =
        !existingRecovery &&
        (resetRequired ||
            remote ||
            (initialPhase?['stage'] == 'completed' &&
                initialPhase?['target'] != target));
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
      return {
        'owner': kakao,
        'identity': identity.kakaoId,
        'fingerprint': identity.fingerprint,
        'connected_at': identity.connectedAt,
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
        if (releaseBinding == null && !localOnly) {
          throw ForeignDatabaseException('계정 변경을 준비하지 못했어요.');
        }
        final prepared =
            await SyncOperationAdmission.runAccountChange<
              AccountChangePreparation?
            >(
              (guard) async {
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
                  localOnly: localOnly,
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
        final publisher = LocalDbService.accountBackupPublisher;
        bool saved;
        if (publisher != null) {
          saved = await publisher(privateBackup!);
        } else {
          final copy = await AccountRecoveryFiles.publicationCopy(
            privateBackup!,
            rootOverride: privateRoot,
          );
          try {
            saved =
                await PublicFileStorage.publish(
                  copy.file,
                  context: ExportStorageAccess.accountInteractionContext
                      ?.call(),
                  databaseOnly: true,
                ) !=
                null;
          } finally {
            await copy.close();
          }
        }
        if (!saved) throw const AccountChangeFailure('backup_not_saved');
        await refresh();
      }

      final result = await SyncOperationAdmission.runAccountChange<bool?>(
        (guard) async {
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
                  if (phase['owner'] != kakao ||
                      phase['target'] != target ||
                      phase['fingerprint'] != identity.fingerprint ||
                      phase['connected_at'] != identity.connectedAt ||
                      (phase['stage'] != 'completed' ||
                              !await AccountRecoveryFiles.ownsPath(
                                File(phase['backup'] as String),
                                rootOverride: privateRoot,
                              )) &&
                          !await File(phase['backup'] as String).exists()) {
                    throw const AccountChangeFailure('recovery_scope');
                  }
                  await _verifyRecovery(guard, phase);
                  if (phase['stage'] == 'completed') {
                    await guard.check();
                    if (await LocalDbService.getMeta(
                          LocalDbService.officialRestartKey,
                        ) !=
                        'true') {
                      throw const AccountChangeFailure('recovery_restart');
                    }
                    await AccountRecoveryFiles.removeCompleted(
                      File(phase['backup'] as String),
                      rootOverride: privateRoot,
                    );
                    return true;
                  }
                } else if (!recovering) {
                  phase = null;
                }
                if (!(resetRequired ||
                    remote ||
                    pending != null ||
                    completedTargetChanged)) {
                  await _personal(guard, d, 'owner', (tx) async {
                    await _meta(tx, LocalDbService.kakaoMemberMetaKey, kakao);
                    if (requestRestart) {
                      await _meta(
                        tx,
                        LocalDbService.officialRestartKey,
                        'true',
                      );
                    }
                  });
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
                  phase = {
                    'v': 1,
                    'stage': 'prepared',
                    'fingerprint': identity.fingerprint,
                    'connected_at': identity.connectedAt,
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
                  if (releaseBinding == null && !localOnly) {
                    throw ForeignDatabaseException('계정 변경이 끝났는지 다시 확인해 주세요.');
                  }
                  await guard.check();
                  if (!localOnly) {
                    await releaseBinding!(
                      guard: guard,
                    ); // HTTP/secure storage outside tx.
                    await guard.check();
                  }
                  // 로컬 모드에서는 원격 해제를 건너뛰고 단계를 넘긴다.
                  // 서버 binding 갱신은 공유 쪽 별도 의무다.
                  phase = {
                    ...phase,
                    'stage': 'central_released',
                    'operation_id': guard.operationId,
                    'receipt_key': guard.receiptKey,
                    'receipt_owner': guard.leaseToken,
                    'receipt_generation': guard.generation,
                  };
                  await _save(guard, d, 'C', phase, pending: true);
                }
                if (phase['stage'] == 'central_released') {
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
            localOnly: localOnly,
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

  /// 세션 있을 때는 공유 officialScope를, 없으면 효과만 직접 실행한다.
  /// 로컬 경로는 admission·파일 잠금·세대 검사를 그대로 쓰고, 206 세션 증명과
  /// 원격 해제를 건너뛴다. 효과 본문은 호출부가 그대로 둔다.
  static Future<T> _scopedEffect<T>({
    required bool localOnly,
    required AccountChangeGuard guard,
    required String digest,
    required Future<T> Function() effect,
  }) {
    if (localOnly) return effect();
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
    if (raw == null) return null;
    try {
      final p = (jsonDecode(raw) as Map).cast<String, dynamic>();
      if (p['v'] != 1 ||
          !const {
            'prepared',
            'central_released',
            'personal_reset',
            'completed',
          }.contains(p['stage']) ||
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

  static Future<void> _verifyRecovery(
    AccountChangeGuard guard,
    Map<String, dynamic> p,
  ) async {
    await guard.check();
    final context = await guard.store.db.query('context', where: 'id=1');
    final beforeRotation =
        guard.datasetId == p['from_dataset'] &&
        const {'prepared', 'central_released'}.contains(p['stage']);
    if (beforeRotation &&
        mapEquals(
          (p['context_before'] as Map?)?.cast<String, Object?>(),
          context.isEmpty ? null : context.single,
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
          !mapEquals(
            (effect['after'] as Map?)?.cast<String, Object?>(),
            context.isEmpty ? null : context.single,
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

  static Future<void> _personal(
    AccountChangeGuard g,
    Database d,
    String step,
    Future<void> Function(Transaction personalTx) body,
  ) => g.write(step, (communityTx) async {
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
