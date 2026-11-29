part of 'legacy_adoption_intake.dart';

enum ReconfirmationLocalFailure { account, pending, evidence }

final class ReconfirmationLocalRejected implements Exception {
  const ReconfirmationLocalRejected(this.reason, [this.diagnostic]);
  final ReconfirmationLocalFailure reason;
  final ReconfirmationReason? diagnostic;
}

final class ReconfirmationLocalSnapshot {
  const ReconfirmationLocalSnapshot._({
    required this.username,
    required this.login,
    required this.personalIdentity,
    required this.externalDigest,
    required this.legacyExternalDigest,
    required this.previousExternalDigest,
    required this.selectedExternalDigest,
    required this.sharingSelected,
    required this.authRevision,
    required this.credentialGeneration,
    required this.sql,
  });

  final String username,
      personalIdentity,
      externalDigest,
      selectedExternalDigest;
  final String? legacyExternalDigest, previousExternalDigest;
  final bool sharingSelected;
  final int authRevision, credentialGeneration;
  final LegacyOwnerLogin login;
  final ReconfirmationSqlSnapshot sql;

  String get loginDigest => reconfirmationDigest('login', [
    login.owner,
    login.member,
    login.connectedAt,
    null,
    login.project,
    login.sessionId,
  ]);
}

final class ReconfirmationSqlSnapshot {
  const ReconfirmationSqlSnapshot._({
    required this.binding,
    required this.original,
    required this.subject,
    required this.digest,
    required this.legacyDigest,
    required this.previousDigest,
    required this.previousNoticeDigest,
    required this.approval,
    required this.denialReason,
    this.loginTransitionPending = false,
  });

  final ReconfirmationBinding binding;
  final Map<String, Object?> original, subject;
  final String digest, denialReason;
  final String? approval, legacyDigest, previousDigest, previousNoticeDigest;
  final bool loginTransitionPending;
}

bool _knownD422StatusMeta(String key, Object? value) =>
    key == statusVerificationKey &&
    value is String &&
    isStatusVerificationRecord(value);

// These exact keys record transport maintenance, delivery telemetry or pacing.
// The manifest marker records which cached list was fetched. The actual
// dataset and writer binding come from context, the receipt and the journal.
const _reconfirmationOperationalMeta = {
  'manifest_scope',
  'upload_pause',
  'progress_report.last',
  'progress_report.maintenance',
  'progress_report.result',
  'raw_backfill_pace',
  'raw_backfill_progress_call',
  'last_status_work_at',
};

Object _reconfirmationConsentEvidence(String raw) {
  final history = jsonDecode(raw);
  // Accept the producer's encoding only. This keeps duplicate keys and other
  // ambiguous encodings byte-sensitive, along with malformed timestamps.
  if (history is! Map<String, dynamic> || jsonEncode(history) != raw) {
    return raw;
  }
  final last = history['last_g1'];
  final success = history['last_success_at'];
  bool timestamp(Object? value) => value is int && value >= 0;
  if ((history.containsKey('last_success_at') && !timestamp(success)) ||
      (history.containsKey('last_g1') &&
          (last is! Map<String, dynamic> || !timestamp(last['at'])))) {
    return raw;
  }
  if (success == null && last == null) return raw;
  return [
    jsonEncode({
      ...history,
      if (success != null) 'last_success_at': true,
      if (last is Map) 'last_g1': {...last, 'at': true},
    }),
  ];
}

bool _reconfirmationNoticeTelemetry(
  String key,
  String raw, {
  String? appVersion,
}) {
  if (key != 'client_notice' && key != 'client_notice_shown') return false;
  try {
    final value = jsonDecode(raw);
    if (value is! Map<String, dynamic> || jsonEncode(value) != raw) {
      return false;
    }
    if (key == 'client_notice_shown') {
      return value.entries.every(
        (e) =>
            reconfirmationHash.hasMatch(e.key) &&
            e.value is int &&
            (e.value as int) >= 0,
      );
    }
    const keys = {'level', 'message', 'min_version', 'url', 'deadline'};
    if (!value.keys.every(keys.contains) ||
        !ClientNotice.valid(value) ||
        !['min_version', 'url'].every(
          (key) =>
              (value[key] as Map).keys.every(const {'pc', 'mobile'}.contains),
        )) {
      return false;
    }
    return value['level'] != 'required' ||
        (appVersion != null &&
            (compareAppVersions(
                      appVersion,
                      (value['min_version'] as Map)['mobile'],
                    ) ??
                    -1) >=
                0 &&
            !ClientNotice.applies(value, appVersion));
  } on FormatException {
    return false;
  }
}

Object _reconfirmationIngestEvidence(String raw) {
  // Keep consent, ownership and any unfamiliar fields in the comparison.
  // Only the two capabilities used to route raw uploads can change freely.
  try {
    final status = jsonDecode(raw);
    if (status is Map<String, dynamic> &&
        status['ingest'] is Map<String, dynamic>) {
      final ingest =
          Map<String, dynamic>.of(status['ingest'] as Map<String, dynamic>)
            ..remove('contracts')
            ..remove('raw_policy_version');
      return {...status, 'ingest': ingest};
    }
  } on FormatException {
    // An unrecognized value remains byte-sensitive.
  }
  return raw;
}

/// An activated approval may already have caused the ordinary status reader
/// to cache the initial, empty ownership snapshot for this exact account.
/// This cache records no restriction or work and supplies no upload proof.
Set<String> _initialOwnershipCache(
  Map<String, String> meta,
  String database,
  String owner,
) {
  final key = ownershipUploadKey(database, owner);
  final snapshotKey = '$key:snapshot';
  final stampKey = '$key:snapshot_meta';
  final rawControl = meta[key];
  final rawSnapshot = meta[snapshotKey];
  final rawStamp = meta[stampKey];
  if (rawControl == null || rawSnapshot == null || rawStamp == null) {
    return const {};
  }
  try {
    final control = AccountUploadControl.parse(jsonDecode(rawControl));
    final snapshot = OwnershipSnapshot.fromStored(jsonDecode(rawSnapshot), null);
    final stamp = jsonDecode(rawStamp);
    if (!control.blocked &&
        control.revision == BigInt.zero &&
        snapshot.revision == '0' &&
        snapshot.exclusions.isEmpty &&
        snapshot.reuploads.isEmpty &&
        reconfirmationKeys(stamp, {'at_ms', 'control'}) &&
        stamp is Map &&
        stamp['at_ms'] is int &&
        (stamp['at_ms'] as int) >= 0 &&
        stamp['control'] == '0') {
      return {key, snapshotKey, stampKey};
    }
  } on FormatException {
    // Invalid cache rows remain an outstanding ownership condition.
  }
  return const {};
}

Never _noReconfirmation(
  ReconfirmationLocalFailure reason, [
  ReconfirmationReason? diagnostic,
]) => throw ReconfirmationLocalRejected(reason, diagnostic);

Never _invalidReconfirmation(ReconfirmationReason diagnostic) =>
    _noReconfirmation(ReconfirmationLocalFailure.evidence, diagnostic);

/// External creation slot tied to this approval's immutable D370 owner digest.
final class ReconfirmationProgress {
  const ReconfirmationProgress._(this.record, this.creation);

  final ReconfirmationRecord record;
  final Map<String, Object?>? creation;

  String? get database => creation?['dbUuid'] as String?;
  bool get activated => creation?['phase'] == 'ACTIVATED';

  static Future<ReconfirmationProgress> read(
    ReconfirmationRecord approved,
    String shared, {
    String? scopeRoot,
  }) async {
    Never invalidRecord() => _noReconfirmation(
      ReconfirmationLocalFailure.evidence,
      ReconfirmationReason.creationRecord,
    );
    final read = await creationRecordRead(shared, scopeRoot: scopeRoot);
    if (read is CreationRecordAbsent) {
      return ReconfirmationProgress._(approved, null);
    }
    if (read is! CreationRecordPresent) invalidRecord();
    final record = read.record;
    final raw = record['intakeEvidence'];
    if (raw is! String ||
        record['logicalStore'] != shared ||
        record['installationId'] != approved.subject['installation'] ||
        record['creator'] != 'legacy-adoption') {
      invalidRecord();
    }
    final envelope = decodeD370OwnerEnvelope(jsonDecode(raw));
    final owner = envelope['owner'] as Map;
    if (envelope['pinSha256'] != approved.subject['native_pin'] ||
        owner['digest'] != approved.ownerDigest ||
        owner['incarnation'] != approved.subject['db_incarnation'] ||
        envelope['operationId'] != record['creationOperationId'] ||
        envelope['dbUuid'] != record['dbUuid']) {
      invalidRecord();
    }
    if (const {'ACTIVATING', 'ACTIVATED'}.contains(record['phase'])) {
      final binding = NeverBoundLedgerBinding.fromRecordValue(
        jsonDecode(record['activation'] as String),
      );
      if (binding.creationOperationId != record['creationOperationId'] ||
          binding.dbUuid != record['dbUuid']) {
        invalidRecord();
      }
    }
    return ReconfirmationProgress._(approved, record);
  }

  void checkCreationSql(Map<String, String> meta) {
    Never invalidReceipt() => _noReconfirmation(
      ReconfirmationLocalFailure.evidence,
      ReconfirmationReason.creationReceipt,
    );
    final raw = meta['creation_receipt'];
    final initial = record.subject['db_incarnation'];
    final found = meta['db_incarnation'];
    if (raw == null) {
      if (found != initial ||
          (creation != null && creation!['phase'] != 'PREPARED')) {
        invalidReceipt();
      }
      return;
    }
    final receipt = CommunityCreationReceipt.parse(raw);
    final slot = creation;
    if (slot == null ||
        receipt == null ||
        found != database ||
        receipt.dbUuid != database ||
        receipt.creationOperationId != slot['creationOperationId'] ||
        receipt.creator != 'legacy-adoption' ||
        receipt.operation != slot['origin'] ||
        receipt.logicalStore != slot['logicalStore'] ||
        receipt.installationId != slot['installationId'] ||
        receipt.revision != 1 ||
        receipt.activation != null ||
        !(receipt.phase == 'PREPARED' && !activated ||
            receipt.phase == 'activated' &&
                (activated || slot['phase'] == 'ACTIVATING'))) {
      invalidReceipt();
    }
    meta.remove('creation_receipt');
    if (initial == null) {
      meta.remove('db_incarnation');
    } else {
      meta['db_incarnation'] = initial as String;
    }
  }
}

extension ReconfirmationIntake on OwnerLegacyIntakeReader {
  Future<String?> readReconfirmationMember(String personal) async {
    final result = await _readPersonal(personal);
    return result.member is String ? result.member as String : null;
  }

  /// The personal and shared reads use separate existing-file handles.
  Future<ReconfirmationLocalSnapshot> readReconfirmation(
    String shared,
    String personalPath,
    String username, {
    ReconfirmationProgress? progress,
    bool allowActive = false,
    bool allowConfirmed = false,
  }) async {
    const absent = RecoveryIntakeReadStatus.absent;
    final auth = CommunityAuthService.configuredProvider;
    final authRevision = auth?.accountIdentityRevision;
    final credentials = StandaloneAuthService.credentialGeneration;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final storedUser = prefs.get(AppPrefsKeys.standaloneUsername);
    if (storedUser != username ||
        prefs.get(AppPrefsKeys.appMode) != 'standalone' ||
        prefs.get(AppPrefsKeys.standaloneDemoMode) == true ||
        (prefs.get(AppPrefsKeys.communityOwnerQuarantined) != null &&
            prefs.get(AppPrefsKeys.communityOwnerQuarantined) != false)) {
      _noReconfirmation(ReconfirmationLocalFailure.account);
    }
    if (prefs.getBool(UserActionNotifier.prefsWriterSuperseded) == true) {
      _noReconfirmation(ReconfirmationLocalFailure.pending);
    }
    final update = prefs.getString(UpdateRequirement.prefsKey);
    var effectiveUpdate = update;
    if (update != null) {
      final required = UpdateRequirement.fromJson(jsonDecode(update));
      if (required.locked &&
          (compareAppVersions(AppVersion.value, required.minVersion) ?? -1) <
              0) {
        _noReconfirmation(ReconfirmationLocalFailure.pending);
      }
      // load() removes a fulfilled requirement. Only the exact encoding
      // produced by applyStatus can be treated as that same unlocked state.
      if (required.locked &&
          required.decidedAt != null &&
          required.decidedAt! >= 0 &&
          jsonEncode(required.toJson()) == update) {
        effectiveUpdate = null;
      }
    }
    final prefsRead = _classifyPrefs(prefs);
    final prefsRev = prefs.get('community_access_revision_v1');
    if (prefsRead.revisionBad ||
        (prefsRev != null &&
            (prefsRead.revision == null || prefsRead.revision! < 0))) {
      _invalidReconfirmation(ReconfirmationReason.prefs);
    }
    if ([
      prefs.get('community_server_consent_lock'),
      prefs.get('community_client_account_lock_v1'),
    ].any((value) => value != null && value != 0)) {
      _noReconfirmation(ReconfirmationLocalFailure.pending);
    }
    final personal = await _readPersonal(
      personalPath,
      strictRestartAbsent: true,
    );
    final files = await _readFiles(personalPath);
    final sharedFiles = await _readFiles(shared);
    if (personal.identity == null ||
        [
          personal.phase,
          personal.restart,
          personal.pending,
          personal.datasetExchange,
          files.exchange,
          sharedFiles.exchange,
        ].any((state) => state != absent) ||
        files.pendingExchange ||
        sharedFiles.pendingExchange) {
      _noReconfirmation(ReconfirmationLocalFailure.pending);
    }
    final secure = await _readSecure();
    final values = secure.values;
    if (values == null ||
        secure.unknownSecure != absent ||
        secure.accessEvidence.contains(RecoveryIntakeReadStatus.malformed)) {
      _invalidReconfirmation(ReconfirmationReason.secure);
    }
    if (DirectKakaoOwner.hasPreparedMarker(values) ||
        const {
          AppPrefsKeys.communityPendingLogin,
          'community_kakao_unlink_probe_v1',
          'community_writer_registration_block_v1',
        }.any(values.containsKey)) {
      _noReconfirmation(ReconfirmationLocalFailure.pending);
    }
    final config = authConfig ?? auth?.config;
    if (config == null || auth == null) {
      _invalidReconfirmation(ReconfirmationReason.authConfig);
    }
    final login = LegacyOwnerLogin.read(
      values[CommunityAuthService.sessionKey],
      config,
    );
    final direct = DirectKakaoOwner.acceptedMarker(values);
    final prefsMember = prefsRead.settings[DirectKakaoOwner.prefsMemberIdKey];
    if (login == null ||
        (login.tag != null && progress?.activated != true) ||
        !reconfirmationMatch(reconfirmationUuid, login.sessionId) ||
        direct == null ||
        direct.member != login.member ||
        (prefsMember != null && prefsMember != direct.member) ||
        personal.member != direct.member) {
      _noReconfirmation(ReconfirmationLocalFailure.account);
    }
    final consent = jsonDecode(
      values[ConsentHistory.key(normalContributor(login.owner))] ?? 'null',
    );
    if (consent is! Map ||
        consent['local_revoke'] == true ||
        consent['suspended'] == true ||
        consent['consent_state'] == 'revoked') {
      _invalidReconfirmation(ReconfirmationReason.history);
    }
    final inspection = await auth.inspectSharedSessionForOwnerChange();
    if (inspection.identityPending ||
        !(login.tag == null
            ? inspection.kind == SharedSessionKind.legacy
            : inspection.loginInstance == login.tag &&
                  const {
                    SharedSessionKind.usable,
                    SharedSessionKind.expired,
                  }.contains(inspection.kind)) ||
        inspection.ownerId != login.owner ||
        inspection.kakaoMemberId != login.member ||
        inspection.projectNamespace != login.project ||
        DateTime.tryParse(
              inspection.connectedAt ?? '',
            )?.toUtc().toIso8601String() !=
            login.connectedAt) {
      _invalidReconfirmation(ReconfirmationReason.session);
    }
    final history = inspection.history.map((row) => row.values).toList();
    final official = await StandaloneAuthService.storedSession();
    final officialEpoch = prefsRead.settings[AppPrefsKeys.officialSessionEpoch];
    if (official == null ||
        !official.ready ||
        official.username != username ||
        official.epoch != (officialEpoch ?? '') ||
        (officialEpoch != null && officialEpoch is! String)) {
      _noReconfirmation(ReconfirmationLocalFailure.account);
    }
    final dataset = datasetKeyForOfficialId(username);
    final target = officialChangeTargetDigest(username);
    if (username.trim().isEmpty) {
      _invalidReconfirmation(ReconfirmationReason.prefs);
    }
    final connection = jsonDecode(values['community_connection_v1'] ?? 'null');
    final db = await openAppDatabase(
      shared,
      readOnly: true,
      singleInstance: false,
    );
    try {
      final sql = await OwnerLegacyIntakeReader._readSnapshot(db, (tx) async {
        final result = await readReconfirmationSql(
          tx,
          login: login,
          dataset: dataset,
          target: target,
          progress: progress,
          allowActive: allowActive,
          allowConfirmed: allowConfirmed,
        );
        final b = result.binding;
        if (!reconfirmationKeys(connection, {
              'v',
              'connection_id',
              'connection_secret',
              'dataset_key',
              'project_namespace',
              'writer_epoch',
            }) ||
            connection is! Map ||
            connection['v'] is! int ||
            connection['v'] != 1 ||
            connection['connection_id'] != b.connection ||
            connection['dataset_key'] != b.dataset ||
            connection['project_namespace'] != login.project ||
            connection['writer_epoch'] is! int ||
            connection['writer_epoch'] != b.epoch ||
            connection['connection_secret'] is! String ||
            (connection['connection_secret'] as String).trim().isEmpty) {
          _invalidReconfirmation(ReconfirmationReason.connection);
        }
        if (reconfirmationDigest('history', history) !=
            result.original['history']) {
          _invalidReconfirmation(ReconfirmationReason.history);
        }
        return result;
      });
      if (authRevision != auth.accountIdentityRevision ||
          credentials != StandaloneAuthService.credentialGeneration ||
          !identical(auth, CommunityAuthService.configuredProvider) ||
          await DatabaseFiles.identity(File(personalPath)) !=
              personal.identity) {
        _noReconfirmation(ReconfirmationLocalFailure.account);
      }
      String digest(
        Map<String, Object?> settings, {
        bool legacy = false,
        bool previous = false,
      }) => reconfirmationDigest('external', [
        settings,
        prefsRev,
        prefs.get(AppPrefsKeys.sharingHadValidConsent),
        prefs.get(UserActionNotifier.prefsWriterSuperseded),
        legacy || previous ? update : effectiveUpdate,
        [direct.member, direct.nonce, personal.member],
        for (final key
            in values.keys
                .where(
                  (key) =>
                      key.startsWith('community_') &&
                      key != CommunityAuthService.sessionKey,
                )
                .toList()
              ..sort())
          [
            key,
            !legacy && key.startsWith('community_consent_history_v1:')
                ? _reconfirmationConsentEvidence(values[key]!)
                : values[key],
          ],
      ]);
      return ReconfirmationLocalSnapshot._(
        username: username,
        login: login,
        authRevision: authRevision!,
        credentialGeneration: credentials,
        personalIdentity: personal.identity!,
        externalDigest: digest(prefsRead.settings),
        previousExternalDigest:
            sql.approval != null && effectiveUpdate != update
            ? digest(prefsRead.settings, previous: true)
            : null,
        legacyExternalDigest: sql.approval == null
            ? null
            : digest(prefsRead.settings, legacy: true),
        selectedExternalDigest: digest({
          ...prefsRead.settings,
          AppPrefsKeys.sharingSelected: true,
        }),
        sharingSelected:
            prefsRead.settings[AppPrefsKeys.sharingSelected] == true,
        sql: sql,
      );
    } finally {
      await db.close();
    }
  }

  /// Called only within the recorder's existing-file write transaction.
  Future<void> recordReconfirmationInTransaction(
    Transaction tx, {
    required ReconfirmationLocalSnapshot baseline,
    required ReconfirmationRecord record,
    required bool Function() fresh,
  }) async {
    final observed = await readReconfirmationSql(
      tx,
      login: baseline.login,
      dataset: baseline.sql.binding.dataset,
      target: baseline.sql.subject['target'] as String,
    );
    const changed = AuthFenceWait('reconfirmation_sql_changed');
    final original = Map<String, Object?>.of(observed.original)
      ..remove('history');
    final storedBaseline = record.fields['baseline'] as Map;
    if (!fresh()) throw const AuthFenceWait('reconfirmation_scope_changed');
    if (observed.digest != baseline.sql.digest ||
        storedBaseline['sql'] != observed.digest ||
        storedBaseline['external'] != baseline.externalDigest ||
        record.denialReason != observed.denialReason ||
        record.subject['login'] != baseline.loginDigest ||
        controlV2Canonical(record.original) != controlV2Canonical(original) ||
        observed.subject.entries.any((e) => e.value != record.subject[e.key])) {
      throw changed;
    }
    if (observed.approval case final String existing) {
      if (ReconfirmationRecord.parse(existing).encoded == record.encoded) {
        return;
      }
      throw const AuthFenceWait('reconfirmation_conflict');
    }
    await tx.insert('meta', {
      'key': reconfirmationKey,
      'value': record.encoded,
    });
    if (!fresh()) throw const AuthFenceWait('reconfirmation_scope_changed');
  }

  /// The same projection is read under the final write transaction by the
  /// recorder. It excludes independent operational state and the approval
  /// under CAS after the full producer inventory has been checked.
  Future<ReconfirmationSqlSnapshot> readReconfirmationSql(
    DatabaseExecutor db, {
    required LegacyOwnerLogin login,
    required String dataset,
    required String target,
    ReconfirmationProgress? progress,
    bool allowActive = false,
    bool allowConfirmed = false,
  }) async {
    final liveMeta = <String, String>{};
    for (final row in await db.query('meta', columns: ['key', 'value'])) {
      final key = row['key'], value = row['value'];
      if (key is! String || value is! String || liveMeta.containsKey(key)) {
        _invalidReconfirmation(ReconfirmationReason.meta);
      }
      liveMeta[key] = value;
    }
    // Creation verification projects the new DB identifier back to the
    // approval's original value. The inventory validates the live rows.
    final meta = Map.of(liveMeta)..remove(statusVerificationKey);
    if (progress != null) {
      if (meta[reconfirmationKey] != progress.record.encoded) {
        _invalidReconfirmation(ReconfirmationReason.approval);
      }
      progress.checkCreationSql(meta);
    }
    final tables = [
      for (final row in await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
      ))
        row['name'] as String,
    ];
    if (tables.any(
      (table) =>
          table != 'android_metadata' &&
          !knownCommunityTablesForIntake.contains(table),
    )) {
      _noReconfirmation(
        ReconfirmationLocalFailure.evidence,
        ReconfirmationReason.recoveryHistory,
      );
    }
    final leaseRows = await readLegacyProducerLeases(db);
    final inventory = await readLegacyProducerRows(
      db,
      meta: liveMeta,
      tables: tables,
      knownMeta: (key) =>
          _knownAdoptionMeta(key) || _knownD422StatusMeta(key, liveMeta[key]),
      leases: leaseRows,
      knownLease: (key) => _isPersonalLease(key) || _isSharedLease(key),
    );
    const absent = RecoveryIntakeReadStatus.absent;
    if (inventory.writers.pending != absent ||
        inventory.unclassified != absent ||
        [
          inventory.writers.receipt,
          inventory.writers.access,
          inventory.writers.journal,
          inventory.writers.recovery,
          inventory.writers.neutral,
          inventory.sharedJournal,
          inventory.sharedAccessEvidence,
          inventory.recoveryHistory,
        ].any(
          (s) =>
              s == RecoveryIntakeReadStatus.malformed ||
              s == RecoveryIntakeReadStatus.unreadable,
        )) {
      _noReconfirmation(
        ReconfirmationLocalFailure.evidence,
        ReconfirmationReason.recoveryHistory,
      );
    }
    // Personal sync and account change use the same lease. Never capture an
    // active writer as the baseline of a new approval. Expired rows remain
    // byte-sensitive, and continuation verifies its own first-bind owner.
    final now = DateTime.now().toUtc();
    if (progress == null &&
        (leaseRows ?? []).any(
          (row) =>
              row['name'] == 'personal_sync' &&
              row['until'] is String &&
              DateTime.tryParse(row['until'] as String)?.isAfter(now) == true,
        )) {
      throw const DatabaseStorageBusy();
    }
    AuthAuthoritySnapshot? authority;
    final database = progress?.database;
    if (progress?.activated == true &&
        database != null &&
        tables.contains('auth_authority') &&
        db is Transaction) {
      authority = await AuthCommitFence(
        store: CommunityStore.attached(db.database),
        dbUuid: database,
      ).readAuthority(db);
    }
    final pendingTag = progress == null
        ? null
        : reconfirmationPendingTag(authority, progress.record, login.owner);
    final prep = tables.contains('auth_transition_preparation')
        ? await db.query('auth_transition_preparation')
        : const <Map<String, Object?>>[];
    bool matchesPrep(Map<String, Object?> row, String tag) =>
        row['producer_version'] == 1 &&
        row['db_incarnation'] == database &&
        row['auth_generation'] == 1 &&
        row['operation_id'] == progress?.record.confirmationId &&
        row['descriptor'] ==
            AuthTransitionTarget.login(login.owner, tag).descriptor;

    if (pendingTag != null) {
      if ((login.tag != null && login.tag != pendingTag) ||
          (prep.isNotEmpty &&
              (prep.length != 1 ||
                  login.tag != pendingTag ||
                  !matchesPrep(prep.single, pendingTag)))) {
        _invalidReconfirmation(ReconfirmationReason.authority);
      }
    } else if (login.tag case final String tag) {
      if (authority?.phase != AuthPhase.stable ||
          authority?.dbUuid != database ||
          authority?.generation != 1 ||
          authority?.ownerId != login.owner ||
          authority?.loginInstance != tag ||
          authority?.row['last_completed_op_id'] !=
              progress?.record.confirmationId ||
          authority?.row['last_completed_generation'] != 1 ||
          authority?.row['last_completed_descriptor'] !=
              AuthTransitionTarget.login(login.owner, tag).descriptor ||
          prep.length != 1 ||
          !matchesPrep(prep.single, tag)) {
        _invalidReconfirmation(ReconfirmationReason.authority);
      }
    } else if (prep.isNotEmpty ||
        authority != null ||
        tables.contains('auth_authority') &&
            (await db.rawQuery(
              'SELECT 1 FROM auth_authority LIMIT 1',
            )).isNotEmpty) {
      _noReconfirmation(ReconfirmationLocalFailure.pending);
    }
    for (final table in ['campaign_attempts', legacyChallengeTable]) {
      if (tables.contains(table) &&
          (await db.rawQuery('SELECT 1 FROM $table LIMIT 1')).isNotEmpty) {
        _noReconfirmation(ReconfirmationLocalFailure.pending);
      }
    }
    final hasActivatedLogin =
        progress?.activated == true && login.tag != null && pendingTag == null;
    final initialOwnershipCache = hasActivatedLogin && database != null
        ? _initialOwnershipCache(meta, database, login.owner)
        : const <String>{};
    if (meta.keys.any(
          (key) =>
              const {
                'revoke_pending',
                'legacy_reset',
                'consent_record_pending_v1',
                'community_auth_generation',
                'kakao_unlink_asked',
                'kakao_unlink_retry_at',
                'writer_reconnect_pending_v1',
                'creation_receipt',
                'control_creation_v1',
                'client_upgrade_required',
              }.contains(key) ||
              (key.startsWith('ownership_upload:') &&
                  !initialOwnershipCache.contains(key)) ||
              key.startsWith('pc_import_current:') ||
              key.startsWith('deletion_pending:'),
        ) ||
        (leaseRows ?? []).any(
          (row) => const {
            'revoke',
            'auth_refresh',
            'v3-attestation',
          }.contains(row['name']),
        )) {
      _noReconfirmation(ReconfirmationLocalFailure.pending);
    }

    final fenceRaw = meta[reconfirmationFenceKey];
    final fence = jsonDecode(fenceRaw ?? 'null');
    if (!reconfirmationKeys(fence, {
          'v',
          'change_id',
          'target_digest',
          'remote_disposition',
          'remote_scopes',
          'external_stamp',
          'fenced_sql_stamp',
        }) ||
        fence is! Map ||
        fence['v'] is! int ||
        fence['v'] != 1 ||
        !reconfirmationMatch(reconfirmationV4, fence['change_id']) ||
        fence['remote_disposition'] != 'pending' ||
        !reconfirmationMatch(reconfirmationHash, fence['external_stamp']) ||
        !reconfirmationMatch(reconfirmationHash, fence['fenced_sql_stamp'])) {
      _invalidReconfirmation(ReconfirmationReason.fence);
    }
    if (fence['target_digest'] != target) {
      _noReconfirmation(ReconfirmationLocalFailure.account);
    }
    final scopes = fence['remote_scopes'];
    if (scopes is! List || scopes.length != 1) {
      _invalidReconfirmation(ReconfirmationReason.fence);
    }
    final scope = scopes.single;
    if (!reconfirmationKeys(scope, {
          'owner',
          'namespace',
          'context',
          'history',
        }) ||
        scope is! Map ||
        scope['owner'] != login.owner ||
        scope['namespace'] != login.project) {
      _invalidReconfirmation(ReconfirmationReason.fence);
    }
    final receipts = meta.keys.where(
      (k) => k.startsWith(reconfirmationReceiptPrefix),
    );
    final receiptKey = receipts.singleOrNull;
    if (receiptKey == null ||
        !validLegacyOfficialChangeReceipt(receiptKey, meta[receiptKey])) {
      _noReconfirmation(
        ReconfirmationLocalFailure.evidence,
        ReconfirmationReason.retainedReceipt,
      );
    }
    final receipt = jsonDecode(meta[receiptKey]!) as Map;
    final effects = receipt['effects'] as List;
    final rawWork = meta['work_generation'];
    final rawSource = meta['source_generation'];
    final local = meta['local_dataset_id'];
    final incarnation = meta['db_incarnation'];
    final denial = meta['access_denial_revision_v1'];
    if (allowConfirmed &&
        allowActive &&
        progress?.activated == true &&
        login.tag != null &&
        meta['access_explicit_denial_v1'] == null) {
      meta['access_explicit_denial_v1'] = progress!.record.denialReason;
    }
    final denialReason = meta['access_explicit_denial_v1'];
    final inactiveReason = reconfirmationInactiveReason(denialReason);
    if (!reconfirmationMatch(reconfirmationUuid, local) ||
        (incarnation != null &&
            !reconfirmationMatch(reconfirmationUuid, incarnation)) ||
        !reconfirmationGeneration(rawWork) ||
        !reconfirmationGeneration(rawSource)) {
      _invalidReconfirmation(ReconfirmationReason.binding);
    }
    if (denial == null ||
        !reconfirmationGeneration(denial) ||
        denial == '0' ||
        inactiveReason == null ||
        (progress != null && denialReason != progress.record.denialReason)) {
      _invalidReconfirmation(ReconfirmationReason.denial);
    }
    if (receipt['generation'] != (rawWork ?? '0') ||
        receipt['operation_id'] == fence['change_id'] ||
        effects.length != 1 ||
        effects.single['effect'] != 'deactivated' ||
        effects.single['before_dataset'] != local ||
        effects.single['after_dataset'] != local) {
      _invalidReconfirmation(ReconfirmationReason.retainedReceipt);
    }
    final before = effects.single['before'] as Map?;
    final after = effects.single['after'] as Map;
    final context = (await db.query('context')).singleOrNull;
    final stored = {...after, 'inactive_reason': inactiveReason};
    if (before == null ||
        before['state'] != 'active' ||
        controlV2Canonical(before) != controlV2Canonical(scope['context'])) {
      _invalidReconfirmation(ReconfirmationReason.retainedReceipt);
    }
    if (!matchesReconfirmationContext(
      context,
      before: before,
      stored: stored,
      allowActive: login.tag == null || pendingTag != null || allowActive,
    )) {
      _invalidReconfirmation(ReconfirmationReason.context);
    }
    final fp = normalContributor(login.owner);
    final connection = stored['connection_id'];
    final grant = stored['consent_grant_id'];
    final epoch = stored['writer_epoch'];
    final app = stored['source_app'];
    final mode = stored['source_mode'];
    final policy = stored['policy_version'];
    final policyHash = stored['consent_text_sha256'];
    if (stored['contributor_fingerprint'] != fp ||
        stored['dataset_key'] != dataset ||
        !reconfirmationMatch(reconfirmationUuid, connection) ||
        !reconfirmationMatch(reconfirmationUuid, grant) ||
        epoch is! int ||
        epoch < 1 ||
        app != 'safetyreport-mobile' ||
        mode != 'standalone' ||
        policy is! String ||
        policy.trim().isEmpty ||
        !reconfirmationMatch(reconfirmationHash, policyHash)) {
      _invalidReconfirmation(ReconfirmationReason.binding);
    }
    if (meta['dataset_history'] case final String history) {
      final parsed = jsonDecode(history);
      if (parsed is! List || parsed.isNotEmpty) {
        _invalidReconfirmation(ReconfirmationReason.history);
      }
    }
    final scopeHistory = scope['history'];
    final expectedHistory = {
      'account': fp,
      'member': login.member,
      'grant': grant,
      'dataset': dataset,
    };
    if (scopeHistory is! List ||
        scopeHistory.isEmpty ||
        scopeHistory.any(
          (row) =>
              controlV2Canonical(row) != controlV2Canonical(expectedHistory),
        )) {
      _invalidReconfirmation(ReconfirmationReason.history);
    }
    final captureOrigin = meta['sharing_capture_origin_v1'];
    Map<String, Object?>? activatedCaptureOrigin;
    if (captureOrigin != null) {
      final raw = jsonDecode(captureOrigin);
      final origin = LocalCaptureOrigin.tryParse(raw);
      final matchesActivatedDb = hasActivatedLogin &&
          database != null &&
          origin?.dbIncarnation == database &&
          origin?.contributorFingerprint == fp &&
          raw is Map<String, dynamic>;
      if (origin == null ||
          !origin.isKnownGrant ||
          origin.ownerId != login.owner ||
          origin.consentGrantId != grant ||
          origin.datasetKey != dataset ||
          origin.localDatasetId != local ||
          (origin.dbIncarnation != incarnation && !matchesActivatedDb) ||
          (origin.connectionId != null && origin.connectionId != connection) ||
          (origin.writerEpoch != null && origin.writerEpoch != epoch)) {
        _noReconfirmation(ReconfirmationLocalFailure.pending);
      }
      if (matchesActivatedDb) {
        activatedCaptureOrigin = raw as Map<String, Object?>;
      }
    }
    if (meta.keys
        .where((k) => k.startsWith('v3_activation:'))
        .any((k) => k != 'v3_activation:${login.owner}/$dataset')) {
      _invalidReconfirmation(ReconfirmationReason.binding);
    }
    final journal = await db.rawQuery('''
      SELECT local_dataset_id, project_namespace, contributor_fingerprint,
             dataset_key, connection_id, consent_grant_id, writer_epoch,
             COUNT(*) AS count
      FROM source_journal
      GROUP BY local_dataset_id, project_namespace, contributor_fingerprint,
               dataset_key, connection_id, consent_grant_id, writer_epoch
    ''');
    Never invalidJournal() => _noReconfirmation(
      ReconfirmationLocalFailure.evidence,
      ReconfirmationReason.journal,
    );
    if (journal.length != 1) invalidJournal();
    final row = journal.single;
    if (row['local_dataset_id'] != local ||
        row['project_namespace'] != login.project ||
        row['contributor_fingerprint'] != fp ||
        row['dataset_key'] != dataset ||
        row['connection_id'] != connection ||
        row['consent_grant_id'] != grant ||
        row['writer_epoch'] != epoch) {
      invalidJournal();
    }
    final guard = progress == null || (login.tag != null && pendingTag == null)
        ? null
        : AccountChangeGuard.current;
    bool ownFirstBindLease(Map<String, Object?> row) =>
        guard != null &&
        progress?.activated == true &&
        db is Transaction &&
        db.database.path == guard.store.path &&
        row['name'] == 'personal_sync' &&
        row['owner'] == guard.leaseToken;
    final bytes = (await db.rawQuery(
      '''
      SELECT key, CAST(key AS BLOB) AS key_bytes, CAST(value AS BLOB) AS value_bytes
      FROM meta WHERE key IN (?, ?)
    ''',
      [reconfirmationFenceKey, receiptKey],
    )).toList();
    if (bytes.length != 2) {
      _invalidReconfirmation(ReconfirmationReason.originalBytes);
    }
    final fenceBytes = bytes.singleWhere(
      (row) => row['key'] == reconfirmationFenceKey,
    );
    final receiptBytes = bytes.singleWhere((row) => row['key'] == receiptKey);
    String hash(Object? raw) =>
        raw is List<int>
        ? sha256.convert(raw).toString()
        : _invalidReconfirmation(ReconfirmationReason.originalBytes);
    final baselineMeta = {
      for (final entry in meta.entries)
        if (entry.key != reconfirmationKey &&
            !initialOwnershipCache.contains(entry.key) &&
            !entry.key.startsWith('cloud_availability:'))
          entry.key: entry.value,
    };
    final baselineTables = tables
        .where(
          (table) =>
              table != 'auth_authority' &&
              table != 'auth_transition_preparation',
        )
        .toList();
    final baselineLeases = [
      for (final row in leaseRows ?? const <Map<String, Object?>>[])
        if (!(row['name'] as String).startsWith('cloud_availability:') &&
            !ownFirstBindLease(row))
          row,
    ];
    // Older sharing starts could save an intent while this approval was still
    // waiting. An intent for the original consent and this exact login is not
    // a change to the approved connection. Keep the row and all of its guards.
    final firstShareRaw = baselineMeta[firstShareConfirmationKey];
    var savedStartForSameScope = false;
    final tag = login.tag;
    if (firstShareRaw != null && progress?.activated == true &&
        database != null && tag != null && pendingTag == null) {
      // The inventory above already rejects malformed confirmation rows.
      final start = FirstShareConfirmation.parse(firstShareRaw);
      savedStartForSameScope =
          !start.hasWriter &&
          !start.newConsent &&
          start.matches(
            ShareUploadScope(
              projectNamespace: login.project,
              ownerId: login.owner,
              datasetKey: dataset,
              localDatasetId: local as String,
              consentGrantId: grant as String,
            ),
            tag,
            database,
          ) &&
          start.revocation == await readStoredRevocationRevision(db);
    }
    final operationalLeases = [
      for (final row in baselineLeases)
        if (row['name'] != 'upload') row,
    ];
    String digest(
      Map<String, Object> values,
      List<Map<String, Object?>> leases,
    ) => reconfirmationDigest('sql', [
      values,
      baselineTables,
      stored,
      journal,
      leases,
    ]);
    ({
      String current,
      String? previousNotice,
      String? previous,
      String? legacy,
    }) compareSql(Map<String, String> baseline) {
      final operationalMeta = {
        for (final entry in baseline.entries)
          if (!_reconfirmationOperationalMeta.contains(entry.key) &&
              !(entry.key == firstShareConfirmationKey && savedStartForSameScope))
            entry.key: entry.key == 'ingest_status'
                ? _reconfirmationIngestEvidence(entry.value)
                : entry.value,
      };
      Map<String, Object> noticeProjection(String? version) => {
        for (final entry in operationalMeta.entries)
          if (!_reconfirmationNoticeTelemetry(
            entry.key,
            baseline[entry.key]!,
            appVersion: version,
          ))
            entry.key: entry.value,
      };
      final retained = meta.containsKey(reconfirmationKey);
      return (
        current: digest(noticeProjection(AppVersion.value), operationalLeases),
        // Preserve exact older comparison forms for retained approvals.
        previousNotice: retained
            ? digest(noticeProjection(null), operationalLeases)
            : null,
        previous: retained ? digest(operationalMeta, operationalLeases) : null,
        legacy: retained ? digest(baseline, baselineLeases) : null,
      );
    }

    var sql = compareSql(baselineMeta);
    if (activatedCaptureOrigin case final origin?) {
      const originKey = 'sharing_capture_origin_v1';
      final sealedSql = (progress!.record.fields['baseline'] as Map)['sql'];
      // The ordinary writer can fill in a missing D, or create its complete
      // origin at revision zero. Each interpretation must reproduce the
      // exact sealed snapshot. No stored row or signed field is rewritten.
      final canBeFirstOrigin =
          reconfirmationKeys(origin, {
            'grant_id', 'owner_id', 'dataset_key', 'local_dataset_id',
            'db_incarnation', 'revocation_revision', 'recorded_at',
            'contributor_fingerprint', 'connection_id', 'writer_epoch',
          }) &&
          origin['revocation_revision'] == 0 &&
          origin['connection_id'] == connection &&
          origin['writer_epoch'] == epoch &&
          (origin['recorded_at'] as String).length == 24;
      for (final compare in [
        () => sql,
        if (canBeFirstOrigin)
          () => compareSql({...baselineMeta}..remove(originKey)),
        if (incarnation == null)
          () => compareSql({
            ...baselineMeta,
            originKey: jsonEncode({...origin, 'db_incarnation': null}),
          }),
      ]) {
        final candidate = compare();
        if ([
          candidate.current, candidate.previousNotice,
          candidate.previous, candidate.legacy,
        ].contains(sealedSql)) {
          sql = candidate;
          break;
        }
      }
    }
    return ReconfirmationSqlSnapshot._(
      binding: (
        owner: login.owner,
        dataset: dataset,
        connection: connection as String,
        grant: grant as String,
        epoch: epoch,
        sourceApp: app as String,
        sourceMode: mode as String,
        policy: policy,
        policyHash: policyHash as String,
      ),
      original: {
        'change_id': fence['change_id'],
        'operation_id': receipt['operation_id'],
        'fence': hash(fenceBytes['value_bytes']),
        'receipt_key': hash(receiptBytes['key_bytes']),
        'receipt': hash(receiptBytes['value_bytes']),
        'scope': reconfirmationDigest('scope', [scope, stored]),
        'history': reconfirmationDigest('history', scopeHistory),
      },
      subject: {
        'target': target,
        'dataset': dataset,
        'local_dataset': local,
        'db_incarnation': incarnation,
        'work_generation': rawWork,
        'source_generation': rawSource,
        'journal': reconfirmationDigest('journal', row),
      },
      digest: sql.current,
      previousNoticeDigest: sql.previousNotice,
      previousDigest: sql.previous,
      legacyDigest: sql.legacy,
      approval: meta[reconfirmationKey],
      denialReason: denialReason!,
      loginTransitionPending: pendingTag != null,
    );
  }
}
