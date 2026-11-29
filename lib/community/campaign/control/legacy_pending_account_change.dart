part of 'legacy_adoption_intake.dart';

enum PendingAccountChangeFailure { personalPending, unavailable, invalid }

final class PendingAccountChangeRejected implements Exception {
  const PendingAccountChangeRejected(this.failure);
  final PendingAccountChangeFailure failure;
}

final class PendingAccountChangeIntake {
  const PendingAccountChangeIntake._({
    required this.source,
    required this.login,
    required this.directNonce,
    required this.personalIdentity,
    required this.sharedIdentity,
    required this.snapshotDigest,
    required this.database,
    required this.work,
    required this.sourceGeneration,
    required this.denial,
    required this.denialReason,
    required this.config,
    required this.accessRevision,
    required this.officialEpoch,
  });

  final PendingAccountChangeSource source;
  final String? database, work, sourceGeneration, accessRevision;
  final String denial, denialReason, officialEpoch;
  final int? config;
  final LegacyOwnerLogin login;
  final String directNonce, personalIdentity, sharedIdentity, snapshotDigest;
}

extension PendingAccountChangeReader on OwnerLegacyIntakeReader {
  Future<bool> hasSettledPersonalAccountChange(
    String personalPath,
    String shared,
    String member,
  ) async {
    final personal = await _readPersonal(personalPath);
    final personalFiles = await _readFiles(personalPath);
    final sharedFiles = await _readFiles(shared);
    return personal.member == member &&
        [
          personal.phase,
          personal.pending,
          personal.restart,
          personal.datasetExchange,
          personalFiles.exchange,
          sharedFiles.exchange,
        ].every((value) => value == RecoveryIntakeReadStatus.absent) &&
        !personalFiles.pendingExchange &&
        !sharedFiles.pendingExchange;
  }

  /// Existing files only. This observation neither binds a login nor selects
  /// a deletion target. The retained D422 key wins even if it cannot be read.
  Future<PendingAccountChangeIntake?> readPendingAccountChange({
    required String shared,
    required String personalPath,
    required String username,
    required CommunityAuthService auth,
  }) async {
    const invalid = PendingAccountChangeRejected(
      PendingAccountChangeFailure.invalid,
    );
    const wait = PendingAccountChangeRejected(
      PendingAccountChangeFailure.unavailable,
    );
    const pending = PendingAccountChangeRejected(
      PendingAccountChangeFailure.personalPending,
    );
    const absent = RecoveryIntakeReadStatus.absent;
    if (!await File(shared).exists()) return null;
    final sharedIdentity = await DatabaseFiles.identity(File(shared));
    final db = await openAppDatabase(
      shared,
      readOnly: true,
      singleInstance: false,
    );
    try {
      final retained = await OwnerLegacyIntakeReader._readSnapshot(db, (
        tx,
      ) async {
        final meta = <String, String>{};
        final rows = await tx.query('meta', columns: ['key', 'value']);
        for (final row in rows) {
          final key = row['key'];
          final value = row['value'];
          if (key is! String || value is! String) throw invalid;
          meta[key] = value;
        }
        return meta;
      });
      final fence = retained[reconfirmationFenceKey];
      if (fence == null ||
          retained.containsKey(reconfirmationKey) ||
          retained.containsKey(reapprovalProgressKey)) {
        return null;
      }
      if (!hasPendingSharedAccountChange(fence)) return null;
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      final prefsRead = _classifyPrefs(prefs);
      final settings = prefsRead.settings;
      if (username.trim().isEmpty ||
          prefs.get(AppPrefsKeys.standaloneUsername) != username ||
          prefs.get(AppPrefsKeys.appMode) != 'standalone' ||
          prefs.get(AppPrefsKeys.standaloneDemoMode) == true ||
          !{
            null,
            false,
          }.contains(prefs.get(AppPrefsKeys.communityOwnerQuarantined)) ||
          prefsRead.revisionBad ||
          !{null, 0}.contains(prefs.get('community_server_consent_lock')) ||
          !{null, 0}.contains(prefs.get('community_client_account_lock_v1'))) {
        throw invalid;
      }
      final local = await _readPersonal(personalPath);
      final personalFiles = await _readFiles(personalPath);
      final sharedFiles = await _readFiles(shared);
      final personalReads = [
        local.phase,
        local.restart,
        local.pending,
        local.datasetExchange,
        personalFiles.exchange,
        sharedFiles.exchange,
      ];
      if (personalReads.contains(RecoveryIntakeReadStatus.unreadable)) {
        throw wait;
      }
      if (personalReads.contains(RecoveryIntakeReadStatus.malformed)) {
        throw invalid;
      }
      if (local.completedOfficialPhase && local.pending == absent &&
          local.restart == absent) {
        // A retained personal reset can already have rotated the local data.
        // Without its exact effect in this source, it cannot authorize another.
        throw invalid;
      }
      if (personalReads.any((state) => state != absent) ||
          personalFiles.pendingExchange ||
          sharedFiles.pendingExchange) {
        throw pending;
      }
      final personalIdentity = local.identity;
      if (personalIdentity == null) throw wait;

      final secure = await _readSecure();
      final values = secure.values;
      if (values == null ||
          secure.unknownSecure == RecoveryIntakeReadStatus.unreadable) {
        throw wait;
      }
      final login = LegacyOwnerLogin.read(
        values[CommunityAuthService.sessionKey],
        auth.config,
      );
      final direct = DirectKakaoOwner.acceptedMarker(values);
      final localMember = settings[DirectKakaoOwner.prefsMemberIdKey];
      if (secure.unknownSecure != absent ||
          secure.accessEvidence.contains(RecoveryIntakeReadStatus.malformed) ||
          DirectKakaoOwner.hasPreparedMarker(values) ||
          const {
            AppPrefsKeys.communityPendingLogin,
            'community_kakao_unlink_probe_v1',
            'community_writer_registration_block_v1',
          }.any(values.containsKey) ||
          login == null ||
          direct == null ||
          login.member != direct.member ||
          local.member != direct.member ||
          (localMember != null && localMember != direct.member) ||
          !reconfirmationMatch(reconfirmationUuid, login.sessionId)) {
        throw invalid;
      }
      final inspection = await auth.inspectSharedSessionForOwnerChange();
      if (inspection.kind == SharedSessionKind.unreadable) throw wait;
      if (inspection.identityPending ||
          inspection.ownerId != login.owner ||
          inspection.kakaoMemberId != login.member ||
          inspection.projectNamespace != login.project ||
          !(login.tag == null
              ? inspection.kind == SharedSessionKind.legacy
              : inspection.loginInstance == login.tag &&
                    const {
                      SharedSessionKind.usable,
                      SharedSessionKind.expired,
                    }.contains(inspection.kind))) {
        throw invalid;
      }
      final fingerprint = normalContributor(login.owner);
      final consent = jsonDecode(
        values[ConsentHistory.key(fingerprint)] ?? 'null',
      );
      if (consent is! Map ||
          consent['local_revoke'] == true ||
          consent['suspended'] == true ||
          consent['consent_state'] == 'revoked') {
        throw invalid;
      }

      final selected = await OwnerLegacyIntakeReader._readSnapshot(db, (
        tx,
      ) async {
        final relevant = await tx.query(
          'meta',
          columns: ['key', 'value'],
          where:
              "key IN (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) OR key GLOB 'official_account_change_receipt:*' OR key GLOB 'deletion_pending:*'",
          whereArgs: [
            reconfirmationFenceKey,
            reconfirmationKey,
            reapprovalProgressKey,
            'local_dataset_id',
            'work_generation',
            'source_generation',
            'db_incarnation',
            'creation_receipt',
            'access_explicit_denial_v1',
            'access_denial_revision_v1',
            'revoke_pending',
          ],
          orderBy: 'key',
        );
        final meta = {
          for (final row in relevant)
            row['key'] as String: row['value'] as String,
        };
        if (meta.entries.any((entry) => retained[entry.key] != entry.value) ||
            meta[reconfirmationFenceKey] != fence ||
            meta.keys.any(
              (key) =>
                  key == 'revoke_pending' ||
                  key.startsWith('deletion_pending:'),
            )) {
          throw invalid;
        }
        final contexts = await tx.query('context');
        final context = contexts.singleOrNull;
        final localDataset = meta['local_dataset_id'];
        final denial = meta['access_denial_revision_v1'];
        if (context == null ||
            context['state'] != 'inactive' ||
            localDataset == null ||
            denial == null ||
            !reconfirmationGeneration(denial) ||
            denial == '0' ||
            !{
              'writer_superseded',
              'reauth_required',
            }.contains(meta['access_explicit_denial_v1'])) {
          throw invalid;
        }
        Future<List<Map<String, Object?>>> optionalTable(String name) async {
          final exists = await tx.rawQuery(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
            [name],
          );
          return exists.isEmpty ? const [] : tx.query(name);
        }

        final authorities = await optionalTable('auth_authority');
        final preparations = await optionalTable('auth_transition_preparation');
        final authority = authorities.singleOrNull;
        final preparation = preparations.singleOrNull;
        if (login.tag == null) {
          if (meta['creation_receipt'] != null ||
              meta['db_incarnation'] != null ||
              authorities.isNotEmpty ||
              preparations.isNotEmpty) {
            throw invalid;
          }
        } else if (authority == null ||
            authority['id'] != 1 ||
            authority['phase'] != 'stable' ||
            authority['format_version'] != 1 ||
            authority['auth_generation'] is! int ||
            (authority['auth_generation'] as int) <= 0 ||
            authority['db_incarnation'] == null ||
            authority['db_incarnation'] != meta['db_incarnation'] ||
            authority['owner_id'] != login.owner ||
            authority['login_instance'] != login.tag ||
            authority['pending_op_id'] != null ||
            preparations.length > 1 ||
            (preparation != null &&
                (preparation['operation_id'] !=
                        authority['last_completed_op_id'] ||
                    preparation['descriptor'] !=
                        authority['last_completed_descriptor'] ||
                    preparation['auth_generation'] !=
                        authority['last_completed_generation']))) {
          throw invalid;
        }

        final receipts = Map<String, String>.fromEntries(
          meta.entries.where(
            (entry) => entry.key.startsWith(reconfirmationReceiptPrefix),
          ),
        );
        if (receipts.length !=
            retained.keys
                .where((key) => key.startsWith(reconfirmationReceiptPrefix))
                .length) {
          throw invalid;
        }
        final source = PendingAccountChangeSource.parse(
          fence: fence,
          receipts: receipts,
          context: context,
          owner: login.owner,
          project: login.project,
          member: login.member,
          target: officialChangeTargetDigest(username),
          localDataset: localDataset,
          generation: meta['work_generation'] ?? '0',
        );
        final currentDataset = datasetKeyForOfficialId(username);
        if (source.observations.every(
          (observation) => observation.pair.datasetKey == currentDataset,
        )) {
          final journal = await tx.rawQuery(
            'SELECT DISTINCT project_namespace, contributor_fingerprint, dataset_key, '
            'connection_id, writer_epoch, consent_grant_id FROM source_journal '
            'WHERE local_dataset_id=?',
            [localDataset],
          );
          if (journal.isEmpty ||
              journal.any(
                (row) =>
                    row['project_namespace'] != login.project ||
                    row['contributor_fingerprint'] != fingerprint ||
                    row['dataset_key'] != currentDataset ||
                    !source.observations.any(
                      (observed) =>
                          row['connection_id'] == observed.pair.connectionId &&
                          row['writer_epoch'] == observed.epoch &&
                          row['consent_grant_id'] == observed.grantId,
                    ),
              )) {
            throw invalid;
          }
        }
        return (
          source: source,
          database: meta['db_incarnation'],
          work: meta['work_generation'],
          sourceGeneration: meta['source_generation'],
          denial: denial,
          denialReason: meta['access_explicit_denial_v1']!,
          sql: [meta, context, authority, preparation],
        );
      });
      final configuration = prefs.get('native_config_generation');
      final access = prefs.get('community_access_revision_v1');
      if ((configuration != null &&
              (configuration is! int || configuration < 0)) ||
          (access != null && !reconfirmationGeneration(access))) {
        throw invalid;
      }
      if (await DatabaseFiles.identity(File(shared)) != sharedIdentity ||
          await DatabaseFiles.identity(File(personalPath)) !=
              personalIdentity) {
        throw wait;
      }
      return PendingAccountChangeIntake._(
        source: selected.source,
        database: selected.database,
        work: selected.work,
        sourceGeneration: selected.sourceGeneration,
        denial: selected.denial,
        denialReason: selected.denialReason,
        config: configuration as int?,
        accessRevision: access as String?,
        officialEpoch: reconfirmationDigest(
          'same_account_official_epoch',
          prefs.get(AppPrefsKeys.officialSessionEpoch),
        ),
        login: login,
        directNonce: direct.nonce,
        personalIdentity: personalIdentity,
        sharedIdentity: sharedIdentity,
        snapshotDigest: reconfirmationDigest('account_change_intake', [
          shared,
          sharedIdentity,
          personalPath,
          personalIdentity,
          login.identity,
          login.sessionId,
          direct.nonce,
          selected.sql,
          configuration,
          access,
          prefs.get(AppPrefsKeys.officialSessionEpoch),
        ]),
      );
    } on AuthFenceWait {
      throw invalid;
    } on FormatException {
      throw invalid;
    } finally {
      await db.close();
    }
  }
}
