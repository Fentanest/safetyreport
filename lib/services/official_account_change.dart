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
      throw ForeignDatabaseException('안전신문고 로그인 계정을 확인할 수 없습니다.');
    }
    if (SyncOperationAdmission.hasOwner) {
      throw DbBusyException(SyncOperationAdmission.busyMessage(null));
    }
    // Retry a failed startup installation before admission/native protection.
    // Installation must not wait for its own account-change unit to drain.
    await AuthProductLifecycle.ensureInstalled();
    // This compatibility/backfill lookup may do HTTP and persist a missing ID.
    // It is deliberately BEFORE admission and every community transaction.
    final kakao = await LocalDbService.currentKakaoId();
    final identity = await LocalDbService.accountChangeIdentity();
    if (identity == null || kakao == null || identity.kakaoId != kakao) {
      throw ForeignDatabaseException('카카오 계정을 확인하지 못했습니다. 다시 인증해 주세요.');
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
      if (await LocalDbService.accountChangeIdentity() != identity ||
          await LocalDbService.getDbPath() != path) {
        throw const AccountChangeFailure('identity_changed');
      }
      memory();
    }

    final result = await SyncOperationAdmission.runAccountChange<bool?>(
      (guard) async {
        final transitions = auth.sessionTransitions;
        if (transitions == null) {
          throw const AuthFenceWait('transition_provider_unavailable');
        }
        return transitions.officialScope(
          guard,
          target,
          readSession: auth.externalAuthSession,
          effect: () => LocalDbService._withFileExclusive(() async {
            try {
              await guard.check();
              final d =
                  await LocalDbService.db; // Open/migrate BEFORE community tx.
              await guard.check();
              final owner = await LocalDbService.dbOwner();
              final prefs = await SharedPreferences.getInstance();
              final quarantined =
                  owner == null &&
                  prefs.getBool(AppPrefsKeys.communityOwnerQuarantined) == true;
              if (quarantined || (owner != null && owner != kakao)) {
                throw ForeignDatabaseException('카카오 계정의 자료 소유권을 확인할 수 없습니다.');
              }
              final remote = await remoteResetRequired?.call() ?? false;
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
                  phase?['stage'] == 'completed' && phase?['target'] != target;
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
                    await _meta(tx, LocalDbService.officialRestartKey, 'true');
                  }
                });
                await guard.check();
                return await LocalDbService.getMeta(
                      LocalDbService.officialRestartKey,
                    ) ==
                    'true';
              }
              if (phase == null) {
                if (confirmReset == null || !await confirmReset()) {
                  throw ForeignDatabaseException(
                    LocalDbService.officialResetMessage,
                  );
                }
                await guard.check();
                if (releaseBinding == null) {
                  throw ForeignDatabaseException('클라우드 계정 변경을 준비하지 못했습니다.');
                }
                final backup = join(
                  LocalDbService.accountBackupDirectory().path,
                  'standalone_backup_${DateTime.now().microsecondsSinceEpoch}.db',
                );
                await copyReadOnlyDatabaseSnapshot(path, backup);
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
                if (releaseBinding == null) {
                  throw ForeignDatabaseException('클라우드 계정 변경을 다시 확인해 주세요.');
                }
                await guard.check();
                await releaseBinding(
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
              return true;
            } finally {
              await LocalDbService.closeDb();
            }
          }),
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
  }

  static Future<Map<String, dynamic>?> _phase() async {
    final raw = await LocalDbService.getMeta(
      LocalDbService.officialChangePhaseKey,
    );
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
