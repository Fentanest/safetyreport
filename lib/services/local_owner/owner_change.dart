part of '../local_db_service.dart';

enum OwnerChangeFailure {
  busy,
  scopeChanged,
  bindingChanged,
  wrongAccount,
  officialLoginRequired,
  unavailable,
  sharingHistory,
}

final class OwnerChangeRejected implements Exception {
  const OwnerChangeRejected(this.failure);
  final OwnerChangeFailure failure;

  @override
  String toString() => switch (failure) {
    OwnerChangeFailure.busy => '동기화나 복원이 끝난 뒤에 연결 계정을 바꿀 수 있어요.',
    OwnerChangeFailure.bindingChanged => '로그인하는 동안 연결 정보가 바뀌었어요. 다시 확인해 주세요.',
    OwnerChangeFailure.wrongAccount => '방금 로그인한 계정은 이 아이디에 연결한 계정과 달라요.',
    OwnerChangeFailure.scopeChanged => '확인하는 동안 계정이나 자료가 바뀌었어요. 다시 확인해 주세요.',
    OwnerChangeFailure.officialLoginRequired =>
      '안전신문고 로그인이 만료됐어요. 설정에서 안전신문고에 다시 로그인해 주세요.',
    OwnerChangeFailure.sharingHistory =>
      '이미 공유한 기록이 있어 이 휴대폰의 연결 계정을 바꿀 수 없어요.',
    OwnerChangeFailure.unavailable => '연결 계정 변경을 확인하지 못했어요. 잠시 뒤 다시 시도해 주세요.',
  };
}

typedef OwnerBindingRecheck =
    Future<Map<String, Object?>> Function({
      required String datasetKey,
      required String expectedBindingRevision,
    });

/// The screen supplies this only after verifying the candidate session's
/// Kakao identity with /user. The callback sends requests as that same session.
final class OwnerChangeSession {
  const OwnerChangeSession({
    required this.kakaoMember,
    required this.isCurrent,
    required this.recheck,
  });
  final String kakaoMember;
  final bool Function() isCurrent;
  final OwnerBindingRecheck recheck;
}

typedef _OfficialOwnerScope = ({
  String datasetKey,
  String epoch,
  int generation,
});
typedef _CommunityOwnerScope = ({
  String? dataset,
  String? incarnation,
  String? generation,
});
typedef _AcceptedOwnerScope = ({
  String? reference,
  String? legacyMember,
  String? revision,
});

/// Opaque snapshot of the original phone data and its screen attempt.
final class OwnerChangeAttempt {
  OwnerChangeAttempt._(
    this._official,
    this._path,
    this._identity,
    this._member,
    this._accepted,
    this._community,
    this._communityIdentity,
    this._sharing,
    this._store,
    this._localOwner,
    this._current,
    this._bindingRevision,
    this._officialRevision,
    this._verificationRevision,
  );
  final _OfficialOwnerScope _official;
  final String _path, _identity, _member;
  final _AcceptedOwnerScope _accepted;
  final _CommunityOwnerScope _community;
  final String _communityIdentity, _sharing;
  final CommunityStore _store;
  final DirectKakaoOwner _localOwner;
  final bool Function() _current;
  final String _bindingRevision;
  final int _officialRevision, _verificationRevision;
  bool _committing = false;
  bool _used = false;
}

/// Show [account] and the backup effect, then pass this object to commit only
/// after the user confirms. Confirming it does not establish any shared rights.
final class OwnerChangeReview {
  OwnerChangeReview._(this._attempt, this._candidate, this._session);
  final OwnerChangeAttempt _attempt;
  final KakaoOwnerCandidate _candidate;
  final OwnerChangeSession _session;
  LocalOwnerAccount get account => _candidate.account;
}

/// Opaque recovery evidence whose current file and marker must be rechecked.
final class InterruptedOwnerChange {
  const InterruptedOwnerChange._(this._path, this._record);
  final String _path;
  final _OwnerChangeRecord _record;

  bool matchesOfficial(String username) =>
      datasetKeyForOfficialId(username) == _record.official.datasetKey;
}

enum OwnerChangeCheckpoint {
  journal,
  credentialPrepared,
  sqlCommitted,
  credentialPublished,
  numberPublished,
  revisionPublished,
  settled,
  markerRemoved,
  credentialDiscarded,
  journalRemoved,
}

/// Local-only persistence for the server-confirmed binding recovery flow.
abstract final class LocalOwnerChange {
  static const _marker = LocalDbService.localOwnerChangeCommitKey;
  static const _storage = FlutterSecureStorage(
    aOptions: appSecureStorageOptions,
    iOptions: appIosSecureStorageOptions,
  );
  static final _memberPattern = RegExp(r'^[1-9][0-9]{0,19}$');
  static final _digest = RegExp(r'^[a-f0-9]{64}$');
  static final _uuid = RegExp(
    r'^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$',
  );

  @visibleForTesting
  static Future<void> Function(OwnerChangeCheckpoint)? afterCheckpoint;

  static File _journal(String path) => File('$path.owner-change.json');
  static File _temporary(String path) => File('${_journal(path).path}.tmp');
  static Future<bool> _hasJournal(String path) async =>
      await _journal(path).exists() || await _temporary(path).exists();

  static Future<bool> _hasExchange(String path) async =>
      await File('$path.exchange.json').exists() ||
      await File('$path.exchange.json.tmp').exists();

  static Never _reject(OwnerChangeFailure reason) =>
      throw OwnerChangeRejected(reason);

  static Never _rejectScope(String code) {
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.owner,
      RuntimeDiagStage.error,
      code: code,
    );
    _reject(OwnerChangeFailure.scopeChanged);
  }

  static void _requireScreen(bool Function() current) {
    if (!current()) _rejectScope('owner_change_screen_lost');
  }

  static void _requireAttemptRevisions(OwnerChangeAttempt attempt) {
    if (StandaloneAuthService.credentialGeneration !=
        attempt._officialRevision) {
      _rejectScope('owner_change_official_generation_changed');
    }
    if (DirectKakaoOwner.lastVerifySeq != attempt._verificationRevision) {
      _rejectScope('owner_change_verification_revision_changed');
    }
  }

  static Future<void> _step(OwnerChangeCheckpoint point) async {
    await afterCheckpoint?.call(point);
  }

  static Future<({_OfficialOwnerScope scope, OfficialSession session})>
  _readOfficial() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final session = await StandaloneAuthService.storedSession();
    final generation = prefs.getInt('native_config_generation') ?? 0;
    final epoch = prefs.getString(AppPrefsKeys.officialSessionEpoch) ?? '';
    if (prefs.getString(AppPrefsKeys.appMode) != 'standalone' ||
        prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true ||
        prefs.getBool(AppPrefsKeys.communityOwnerQuarantined) == true ||
        generation < 0 ||
        session == null ||
        !session.ready ||
        session.username != prefs.getString(AppPrefsKeys.standaloneUsername) ||
        session.epoch != epoch) {
      _rejectScope('owner_change_official_scope_changed');
    }
    return (
      scope: (
        datasetKey: datasetKeyForOfficialId(session.username),
        epoch: epoch,
        generation: generation,
      ),
      session: session,
    );
  }

  static bool _expiresWithin(OfficialSession session, Duration interval) {
    final expiry = session.expiresAt;
    return expiry != null &&
        expiry <= DateTime.now().add(interval).millisecondsSinceEpoch;
  }

  static Future<_OfficialOwnerScope> _official({bool recovery = false}) async {
    final observed = await _readOfficial();
    if (!recovery && _expiresWithin(observed.session, Duration.zero)) {
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.owner,
        RuntimeDiagStage.error,
        code: 'owner_change_official_login_required',
      );
      _reject(OwnerChangeFailure.officialLoginRequired);
    }
    return observed.scope;
  }

  /// Refresh outside any DB lease. A token or cookie rotation keeps the
  /// official scope. A different login, even to the same ID, cannot rebase it.
  static Future<_OfficialOwnerScope> _freshOfficial(
    int credentials, {
    _OfficialOwnerScope? expected,
  }) async {
    final before = await _readOfficial();
    void requireSame(_OfficialOwnerScope actual) {
      if (credentials != StandaloneAuthService.credentialGeneration ||
          actual != (expected ?? before.scope)) {
        _rejectScope('owner_change_official_scope_changed');
      }
    }

    requireSame(before.scope);
    if (!_expiresWithin(
      before.session,
      StandaloneAuthService.tokenExpiryBuffer,
    )) {
      return before.scope;
    }
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.owner,
      RuntimeDiagStage.start,
      code: 'owner_change_official_refresh',
    );
    try {
      await StandaloneAuthService.ensureValidSession();
    } on TokenExpiredException {
      requireSame((await _readOfficial()).scope);
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.owner,
        RuntimeDiagStage.error,
        code: 'owner_change_official_login_required',
      );
      _reject(OwnerChangeFailure.officialLoginRequired);
    } on AuthTemporarilyUnavailableException {
      requireSame((await _readOfficial()).scope);
      RuntimeDiagnostics.emit(
        RuntimeDiagEvent.owner,
        RuntimeDiagStage.error,
        code: 'owner_change_official_refresh_failed',
      );
      _reject(OwnerChangeFailure.unavailable);
    }
    final after = await _official();
    requireSame(after);
    RuntimeDiagnostics.emit(
      RuntimeDiagEvent.owner,
      RuntimeDiagStage.result,
      code: 'owner_change_official_refresh',
    );
    return after;
  }

  static Future<_AcceptedOwnerScope> _accepted(DirectKakaoOwner owner) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return (
      reference: await owner.readAcceptedReference(),
      legacyMember: prefs.getString(DirectKakaoOwner.prefsMemberIdKey),
      revision: prefs.getString(DirectKakaoOwner.prefsOwnerRevisionKey),
    );
  }

  static void _requireIdle() {
    if (LocalDbService.hasBackgroundWork ||
        LocalDbService.closeRequested ||
        OwnershipBroker.engine.inspectSharedActivity() !=
            SharedOwnedActivity.none) {
      _reject(OwnerChangeFailure.busy);
    }
  }

  static void _requireEntryAvailable() {
    _requireIdle();
    if (SyncOperationAdmission.hasOwner || LocalDbService._fileOp != null) {
      _reject(OwnerChangeFailure.busy);
    }
  }

  static Future<String> _sharing() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final storage = await _storage.readAll();
    final session = await CommunityAuthService.instance
        .inspectSharedSessionForOwnerChange();
    if (session.kind == SharedSessionKind.invalid ||
        session.kind == SharedSessionKind.unreadable) {
      _reject(OwnerChangeFailure.unavailable);
    }
    if (session.hasSession &&
        (session.loginInstance?.isNotEmpty != true &&
            session.connectedAt == null)) {
      _reject(OwnerChangeFailure.unavailable);
    }
    if (prefs.getBool(AppPrefsKeys.sharingHadValidConsent) == true ||
        session.bindingPresent ||
        session.history.any(
          (event) =>
              event.grantId != null ||
              event.datasetKey != null ||
              event.localMemberId != null,
        ) ||
        storage.containsKey('community_connection_v1')) {
      _reject(OwnerChangeFailure.sharingHistory);
    }
    for (final entry in storage.entries) {
      if (!entry.key.startsWith('community_consent_history_v1:')) continue;
      final history = jsonDecode(entry.value);
      if (history is! Map || history['transitions'] is! List) {
        _reject(OwnerChangeFailure.unavailable);
      }
      bool obligation(Map row) =>
          row['grant_id'] != null ||
          row['catchup_grant'] != null ||
          row['accepted_explicitly'] == true ||
          row['local_revoke'] == true ||
          const {'active', 'revoked'}.contains(row['consent_state']);
      if (obligation(history) ||
          (history['transitions'] as List).any(
            (row) => row is! Map || obligation(row),
          )) {
        _reject(OwnerChangeFailure.sharingHistory);
      }
    }
    return crypto.sha256
        .convert(
          utf8.encode(
            jsonEncode({
              'selected': prefs.getBool(AppPrefsKeys.sharingSelected),
              'session': {
                'state': switch (session.kind) {
                  SharedSessionKind.usable ||
                  SharedSessionKind.expired => 'active',
                  _ => session.kind.name,
                },
                'owner': session.ownerId,
                'login': session.loginInstance,
                'connected': session.connectedAt,
                'member': session.kakaoMemberId,
                'namespace': session.projectNamespace,
              },
              'history': session.history.map((entry) => entry.values).toList(),
            }),
          ),
        )
        .toString();
  }

  /// Called after an authenticated 'other' response for the active official
  /// dataset. No personal-data provenance marker is required.
  static Future<OwnerChangeAttempt> capture({
    required String datasetKey,
    required String authenticatedMember,
    required Map<String, Object?> conflict,
    required bool Function() current,
    DirectKakaoOwner? owner,
    String? scopeRoot,
  }) async {
    final revision = conflict['binding_revision'];
    final protocol = conflict['protocol'];
    if (protocol is! int ||
        (protocol != 1 && protocol != 2) ||
        conflict['state'] != 'other' ||
        revision is! String ||
        !_uuid.hasMatch(revision)) {
      _reject(OwnerChangeFailure.bindingChanged);
    }
    _requireScreen(current);
    if (!_memberPattern.hasMatch(authenticatedMember)) {
      _rejectScope('owner_change_direct_member_changed');
    }
    _requireEntryAvailable();
    final local = owner ?? DirectKakaoOwner.instance;
    final credentials = StandaloneAuthService.credentialGeneration;
    final official = (await _readOfficial()).scope;
    if (datasetKey != official.datasetKey) {
      _rejectScope('owner_change_official_scope_changed');
    }
    final path = await LocalDbService.getDbPath();
    if (await _hasExchange(path) || await _hasJournal(path)) {
      _reject(OwnerChangeFailure.busy);
    }
    if (!await File(path).exists()) {
      _rejectScope('owner_change_personal_file_changed');
    }
    final personal = await LocalDbService.db;
    final identity = await DatabaseFiles.identity(File(path));
    await _requirePersonal(personal, authenticatedMember, official);
    if (await local.currentKakaoId() != authenticatedMember) {
      _reject(OwnerChangeFailure.wrongAccount);
    }
    final accepted = await _accepted(local);
    final sharing = await _sharing();
    final store = await CommunityStore.open(scopeRoot: scopeRoot);
    final communityIdentity = await DatabaseFiles.identity(File(store.path));
    final community = await store.transaction((tx) => _privateScope(store, tx));
    final attempt = OwnerChangeAttempt._(
      official,
      path,
      identity,
      authenticatedMember,
      accepted,
      community,
      communityIdentity,
      sharing,
      store,
      local,
      current,
      revision,
      credentials,
      DirectKakaoOwner.lastVerifySeq,
    );
    await _freshOfficial(credentials, expected: official);
    await _recheck(attempt, personal);
    return attempt;
  }

  static Future<_CommunityOwnerScope> _privateScope(
    CommunityStore store,
    Transaction tx, {
    String? ownLease,
  }) async {
    try {
      return await requirePrivateOwnerChangeScope(
        store,
        tx,
        ownLease: ownLease,
      );
    } on AuthFenceWait catch (e) {
      _reject(switch (e.code) {
        'owner_change_busy' => OwnerChangeFailure.busy,
        'owner_change_shared_history' => OwnerChangeFailure.sharingHistory,
        _ => OwnerChangeFailure.unavailable,
      });
    }
  }

  static Future<void> _recheckPrivate(
    OwnerChangeAttempt a, {
    String? ownLease,
  }) async {
    final current = await a._store.transaction(
      (tx) => _privateScope(a._store, tx, ownLease: ownLease),
    );
    if (current != a._community) {
      _rejectScope('owner_change_community_scope_changed');
    }
  }

  /// The first B read determines whether the confirmation may be displayed.
  static Future<OwnerChangeReview> review(
    OwnerChangeAttempt attempt, {
    required KakaoOwnerCandidate candidate,
    required OwnerChangeSession session,
  }) async {
    final review = OwnerChangeReview._(attempt, candidate, session);
    _requireEntryAvailable();
    _memory(review);
    if (session.kakaoMember != candidate.account.memberId ||
        session.kakaoMember == attempt._member) {
      _reject(OwnerChangeFailure.wrongAccount);
    }
    await _freshOfficial(
      attempt._officialRevision,
      expected: attempt._official,
    );
    if (!await candidate.isCurrent()) {
      _rejectScope('owner_change_candidate_stale');
    }
    await _confirmBinding(review);
    await _recheck(attempt, await LocalDbService.db);
    await _recheckPrivate(attempt);
    return review;
  }

  static void _memory(OwnerChangeReview review) {
    final a = review._attempt;
    if (a._used) _rejectScope('owner_change_attempt_used');
    _requireScreen(a._current);
    if (!review._session.isCurrent() || !review._candidate.selectionCurrent) {
      _rejectScope('owner_change_candidate_stale');
    }
    _requireAttemptRevisions(a);
    _requireIdle();
  }

  static Future<void> _confirmBinding(OwnerChangeReview review) async {
    _memory(review);
    final a = review._attempt;
    final result = await review._session.recheck(
      datasetKey: a._official.datasetKey,
      expectedBindingRevision: a._bindingRevision,
    );
    _memory(review);
    final protocol = result['protocol'];
    if (protocol is! int ||
        (protocol != 1 && protocol != 2) ||
        result.length != 2) {
      _reject(OwnerChangeFailure.unavailable);
    }
    switch (result['state']) {
      case 'confirmed':
        return;
      case 'wrong_account':
        _reject(OwnerChangeFailure.wrongAccount);
      case 'binding_changed':
        _reject(OwnerChangeFailure.bindingChanged);
      default:
        _reject(OwnerChangeFailure.unavailable);
    }
  }

  /// Called once the user confirms the review. The network recheck completes
  /// before taking either the work lease or the file exchange lease.
  static Future<void> commit(OwnerChangeReview review) async {
    final a = review._attempt;
    _requireEntryAvailable();
    _memory(review);
    if (a._committing) _reject(OwnerChangeFailure.busy);
    a._committing = true;
    try {
      await _freshOfficial(a._officialRevision, expected: a._official);
      if (!await review._candidate.isCurrent()) {
        _rejectScope('owner_change_candidate_stale');
      }
      await _confirmBinding(review);
      await _recheckPrivate(a);
      final changed = await SyncOperationAdmission.runAccountChange<bool>(
        (guard) => LocalDbService._withFileExclusive(() async {
          _memory(review);
          if (await LocalDbService.getDbPath() != a._path ||
              await _hasExchange(a._path)) {
            _rejectScope('owner_change_personal_file_changed');
          }
          await DatabaseStorage.requireClosedExchange(a._path);
          final personal = await openAppDatabase(
            a._path,
            singleInstance: false,
          );
          try {
            await _recheck(a, personal);
            await _recheckPrivate(a, ownLease: guard.leaseToken);
            await personal.execute('PRAGMA synchronous=FULL');
            final candidate = review._candidate;
            final operation = newUuidV4();
            final record = _OwnerChangeRecord(
              operation,
              a._official,
              a._identity,
              a._member,
              candidate.account.memberId,
              a._accepted,
              candidate.credential.reference,
              a._communityIdentity,
              a._community,
            );
            await a._localOwner.withChangeCandidate(candidate, () async {
              var committed = false;
              try {
                _memory(review);
                await DatabaseFiles.writeJournal(
                  _journal(a._path),
                  record.toJson(),
                );
                await _step(OwnerChangeCheckpoint.journal);
                await a._localOwner.prepareOwnerChange(operation, candidate);
                await _step(OwnerChangeCheckpoint.credentialPrepared);
                await _recheck(a, personal);
                _memory(review);
                // The community transaction prevents obligation and dataset writers
                // while the personal transaction publishes the owner and marker.
                // Secure storage and the official session were read above.
                await guard.store.transaction((tx) async {
                  final admission = SyncOperationAdmission.transitionAdmission(
                    guard.store,
                  );
                  if (admission == null || !await admission.current(tx)) {
                    _reject(OwnerChangeFailure.busy);
                  }
                  if (await _privateScope(
                        guard.store,
                        tx,
                        ownLease: guard.leaseToken,
                      ) !=
                      a._community) {
                    _rejectScope('owner_change_community_scope_changed');
                  }
                  await personal.transaction((person) async {
                    await _requirePersonal(person, a._member, a._official);
                    _memory(review);
                    final count = await person.update(
                      'sync_meta',
                      {'value': record.to},
                      where: 'key=? AND value=?',
                      whereArgs: [LocalDbService.kakaoMemberMetaKey, a._member],
                    );
                    if (count != 1) {
                      _rejectScope('owner_change_personal_scope_changed');
                    }
                    await person.insert('sync_meta', {
                      'key': _marker,
                      'value': operation,
                    });
                    _memory(review);
                  });
                  committed = true;
                });
                await _step(OwnerChangeCheckpoint.sqlCommitted);
                await _finish(a._path, personal, record, a._localOwner);
              } on OwnerChangeRejected {
                // A positively rejected pre-commit check leaves no active
                // work to recover. Ambiguous storage/SQL failures keep the log.
                if (!committed) {
                  await _discard(a._path, operation, a._localOwner);
                }
                rethrow;
              }
            });
          } finally {
            await personal.close();
          }
          return true;
        }, refuseIfBusy: true),
        false,
        refreshScope: () async {
          _memory(review);
          await _recheck(a, await LocalDbService.db);
        },
        checkMemory: () => _memory(review),
        openStore: () async => a._store,
      );
      if (!changed) _reject(OwnerChangeFailure.busy);
      a._used = true;
      LocalDbService.invalidateCaches();
      LocalDbService._notifyDatabaseReplaced();
    } on DatabaseStorageBusy {
      _reject(OwnerChangeFailure.busy);
    } on AccountChangeFailure {
      _rejectScope('owner_change_admission_scope_changed');
    } finally {
      a._committing = false;
    }
  }

  static Future<void> _recheck(
    OwnerChangeAttempt a,
    DatabaseExecutor personal,
  ) async {
    _requireScreen(a._current);
    _requireAttemptRevisions(a);
    if (await _official() != a._official) {
      _rejectScope('owner_change_official_snapshot_changed');
    }
    if (await LocalDbService.getDbPath() != a._path ||
        await DatabaseFiles.identity(File(a._path)) != a._identity) {
      _rejectScope('owner_change_personal_file_changed');
    }
    if (await DatabaseFiles.identity(File(a._store.path)) !=
        a._communityIdentity) {
      _rejectScope('owner_change_community_file_changed');
    }
    if (await a._localOwner.currentKakaoId() != a._member) {
      _rejectScope('owner_change_direct_member_changed');
    }
    if (await _accepted(a._localOwner) != a._accepted) {
      _rejectScope('owner_change_accepted_scope_changed');
    }
    if (await _sharing() != a._sharing) {
      _rejectScope('owner_change_sharing_scope_changed');
    }
    _requireScreen(a._current);
    await _requirePersonal(personal, a._member, a._official);
  }

  static Future<void> _requirePersonal(
    DatabaseExecutor db,
    String member,
    _OfficialOwnerScope official,
  ) async {
    if (await _OfficialAccountChange._readMeta(
              db,
              LocalDbService.kakaoMemberMetaKey,
            ) !=
            member ||
        await _OfficialAccountChange._readMeta(
              db,
              LocalDbService.officialChangePendingKey,
            ) !=
            null) {
      _rejectScope('owner_change_personal_scope_changed');
    }
    final phase = await _OfficialAccountChange._phase(database: db);
    if (phase != null &&
        (phase['stage'] != 'completed' ||
            phase['target'] != official.datasetKey)) {
      _rejectScope('owner_change_personal_scope_changed');
    }
    await _requireNoMarker(db);
    // 다시 불러오기가 끝나지 않았으면(진행·일시정지·누락 수락 대기) 계정을 바꾸지 않는다.
    // 그 상태는 개인 DB 에 있다(이슈 152).
    if (await PersonalRebuildState.hasUnfinishedRun(db)) {
      _reject(OwnerChangeFailure.busy);
    }
  }

  static Future<void> _requireNoMarker(DatabaseExecutor db) async {
    if (await _OfficialAccountChange._readMeta(db, _marker) != null) {
      _reject(OwnerChangeFailure.unavailable);
    }
  }

  static Future<_OwnerChangeRecord> _readRecord(String path) async =>
      _OwnerChangeRecord.parse(
        jsonDecode(utf8.decode(await DatabaseFiles.readBytes(_journal(path)))),
      );

  static Future<bool> _hasCommittedOwner(
    DatabaseExecutor db,
    _OwnerChangeRecord record,
  ) async {
    final member = await _OfficialAccountChange._readMeta(
      db,
      LocalDbService.kakaoMemberMetaKey,
    );
    final marker = await _OfficialAccountChange._readMeta(db, _marker);
    return member == record.to &&
        (marker == record.operation || (marker == null && record.settled));
  }

  static Future<void> _requireRecoveryData(
    String path,
    _OwnerChangeRecord record,
  ) async {
    final communityPath = join(dirname(path), communityStoreFileName);
    final currentPath = await LocalDbService.getDbPath();
    if ((await DatabaseStorage.resolve(currentPath)).path !=
            (await DatabaseStorage.resolve(path)).path ||
        await DatabaseFiles.identity(File(path)) != record.identity) {
      _rejectScope('owner_change_personal_file_changed');
    }
    if (await DatabaseFiles.identity(File(communityPath)) !=
        record.communityIdentity) {
      _rejectScope('owner_change_community_file_changed');
    }
    final community = await openAppDatabase(
      communityPath,
      readOnly: true,
      singleInstance: false,
    );
    try {
      final rows = await community.query(
        'meta',
        columns: ['key', 'value'],
        where: 'key IN (?,?,?)',
        whereArgs: ['local_dataset_id', 'db_incarnation', 'work_generation'],
      );
      final values = {
        for (final row in rows) row['key']: row['value'] as String?,
      };
      final scope = (
        dataset: values['local_dataset_id'],
        incarnation: values['db_incarnation'],
        generation: values['work_generation'],
      );
      if (scope != record.community) {
        _rejectScope('owner_change_community_scope_changed');
      }
    } finally {
      await community.close();
    }
  }

  /// A recovery screen can inspect the committed marker without publishing a
  /// DB handle or guessing the owner when the official session scope has moved.
  static Future<InterruptedOwnerChange?> interruptedChange() async {
    final path = await LocalDbService.getDbPath();
    if (!await _journal(path).exists() || !await File(path).exists()) {
      return null;
    }
    if (await _hasExchange(path)) return null;
    return DatabaseStorage.readActivity(path, () async {
      if (!await _journal(path).exists()) return null;
      final record = await _readRecord(path);
      final db = await openAppDatabase(
        path,
        readOnly: true,
        singleInstance: false,
      );
      try {
        if (!await _hasCommittedOwner(db, record)) return null;
      } finally {
        await db.close();
      }
      await _requireRecoveryData(path, record);
      if (!record.needsConfirmation && await _recoveryOfficialMatches(record)) {
        return null;
      }
      return InterruptedOwnerChange._(path, record);
    });
  }

  static Future<bool> _recoveryOfficialMatches(
    _OwnerChangeRecord record,
  ) async {
    try {
      return await _official(recovery: true) == record.official;
    } on OwnerChangeRejected {
      return false;
    }
  }

  static Future<T> _withInterruptedFile<T>(
    InterruptedOwnerChange change,
    Future<T> Function(Database db, _OwnerChangeRecord record) action,
  ) async {
    try {
      return await LocalDbService._withFileExclusive(
        () async {
          final path = change._path;
          if (await _hasExchange(path)) _reject(OwnerChangeFailure.busy);
          await DatabaseStorage.requireClosedExchange(path);
          final record = await _readRecord(path);
          if (!record.sameCheckpoint(change._record)) {
            _rejectScope('owner_change_recovery_checkpoint_changed');
          }
          await _requireRecoveryData(path, record);
          final db = await openAppDatabase(path, singleInstance: false);
          try {
            if (!await _hasCommittedOwner(db, record)) {
              _rejectScope('owner_change_personal_scope_changed');
            }
            return await action(db, record);
          } finally {
            await db.close();
          }
        },
        refuseIfBusy: true,
        recoverOwnerChange: false,
      );
    } on DatabaseStorageBusy {
      _reject(OwnerChangeFailure.busy);
    }
  }

  /// Keep the committed marker protected through a separate official login.
  static Future<void> requireInterruptedOwnerConfirmation(
    InterruptedOwnerChange change,
  ) => _withInterruptedFile(
    change,
    (_, record) => _markConfirmationNeeded(change._path, record),
  );

  static Future<void> _markConfirmationNeeded(
    String path,
    _OwnerChangeRecord record,
  ) async {
    if (record.needsConfirmation) return;
    final waiting = record.withOfficial(
      record.official,
      needsConfirmation: true,
    );
    await DatabaseFiles.writeJournal(
      _journal(path),
      waiting.toJson(settled: waiting.settled),
    );
  }

  static Future<bool> canConfirmInterruptedOwner(
    InterruptedOwnerChange change,
  ) async {
    try {
      final actual = await _official();
      return actual.datasetKey == change._record.official.datasetKey;
    } on OwnerChangeRejected {
      return false;
    }
  }

  /// Resume an already committed owner after an explicit fresh direct
  /// confirmation and, if needed, login to the original official account.
  static Future<void> resumeInterruptedChange({
    required InterruptedOwnerChange change,
    required DirectKakaoOwner localOwner,
    required LocalOwnerVerified confirmation,
    required bool Function() screenCurrent,
  }) async {
    if (confirmation.memberId != change._record.to) {
      _reject(OwnerChangeFailure.wrongAccount);
    }
    _requireIdle();
    _requireScreen(screenCurrent);
    final official = await _official();
    if (official.datasetKey != change._record.official.datasetKey) {
      _rejectScope('owner_change_official_snapshot_changed');
    }
    final accepted = await localOwner.withRecoveryConfirmation(
      confirmation,
      () => _withInterruptedFile(change, (db, record) async {
        if (await _official() != official) {
          _rejectScope('owner_change_official_snapshot_changed');
        }
        _requireScreen(screenCurrent);
        await db.execute('PRAGMA synchronous=FULL');
        final rebased = record.withOfficial(official);
        await DatabaseFiles.writeJournal(
          _journal(change._path),
          rebased.toJson(settled: rebased.settled),
        );
        await _finish(change._path, db, rebased, localOwner);
      }),
    );
    if (!accepted) _rejectScope('owner_change_candidate_stale');
    LocalDbService.invalidateCaches();
  }

  /// Called under the existing physical file exchange lease before ordinary
  /// UI, worker, export or restore access. Recovery reads no server.
  static Future<void> _recover(String path) async {
    if (!await _hasJournal(path)) return;
    if (await _hasExchange(path) || !await File(path).exists()) {
      _reject(OwnerChangeFailure.unavailable);
    }
    await DatabaseStorage.requireClosedExchange(path);
    final db = await openAppDatabase(path, singleInstance: false);
    try {
      final journal = _journal(path);
      if (!await journal.exists()) {
        // A first interrupted journal write precedes every credential/SQL write.
        await _requireNoMarker(db);
        await DatabaseFiles.remove(_temporary(path));
        return;
      }
      final record = await _readRecord(path);
      await _requireRecoveryData(path, record);
      if (record.needsConfirmation || !await _recoveryOfficialMatches(record)) {
        if (await _hasCommittedOwner(db, record)) {
          await _markConfirmationNeeded(path, record);
        }
        _rejectScope('owner_change_recovery_confirmation_required');
      }

      final local = DirectKakaoOwner.instance;
      final member = await _OfficialAccountChange._readMeta(
        db,
        LocalDbService.kakaoMemberMetaKey,
      );
      final marker = await _OfficialAccountChange._readMeta(db, _marker);
      if (member == record.from && marker == null && !record.settled) {
        if (await local.currentKakaoId() != record.from) {
          _rejectScope('owner_change_direct_member_changed');
        }
        if (await _accepted(local) != record.accepted) {
          _rejectScope('owner_change_accepted_scope_changed');
        }
        await _discard(path, record.operation, local);
        return;
      }
      if (member != record.to ||
          (marker != record.operation && !(marker == null && record.settled))) {
        _reject(OwnerChangeFailure.unavailable);
      }
      await db.execute('PRAGMA synchronous=FULL');
      await _finish(path, db, record, local);
    } finally {
      await db.close();
    }
  }

  static Future<void> _discard(
    String path,
    String operation,
    DirectKakaoOwner owner,
  ) async {
    await owner.discardPreparedOwner(operation);
    await DatabaseFiles.remove(_temporary(path));
    await DatabaseFiles.remove(_journal(path));
  }

  static Future<void> _finish(
    String path,
    Database db,
    _OwnerChangeRecord record,
    DirectKakaoOwner owner,
  ) async {
    final state = await _accepted(owner);
    final newState = (
      reference: record.reference,
      legacyMember: record.to,
      revision: record.operation,
    );
    final legalPartial =
        state.reference == newState.reference &&
        (state.legacyMember == record.accepted.legacyMember ||
            state.legacyMember == record.to) &&
        (state.revision == record.accepted.revision ||
            (state.legacyMember == record.to &&
                state.revision == record.operation));
    if (record.settled
        ? state != newState
        : state != record.accepted && !legalPartial) {
      _rejectScope('owner_change_accepted_scope_changed');
    }
    if (!record.settled) {
      await owner.publishPreparedOwner(
        operation: record.operation,
        member: record.to,
        reference: record.reference,
      );
      await _step(OwnerChangeCheckpoint.credentialPublished);
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setString(
        DirectKakaoOwner.prefsMemberIdKey,
        record.to,
      )) {
        _reject(OwnerChangeFailure.unavailable);
      }
      await _step(OwnerChangeCheckpoint.numberPublished);
      if (!await prefs.setString(
        DirectKakaoOwner.prefsOwnerRevisionKey,
        record.operation,
      )) {
        _reject(OwnerChangeFailure.unavailable);
      }
      await PrivateFiles.commitOwnerCredentials(
        appSecureStorageNamespace,
        includeOwnerPreferences: true,
      );
      if (await _accepted(owner) != newState) {
        _reject(OwnerChangeFailure.unavailable);
      }
      await _step(OwnerChangeCheckpoint.revisionPublished);
      await DatabaseFiles.writeJournal(
        _journal(path),
        record.toJson(settled: true),
      );
      await _step(OwnerChangeCheckpoint.settled);
    }
    DirectKakaoOwner.invalidateOwnerConfirmations();
    await db.delete(
      'sync_meta',
      where: 'key=? AND value=?',
      whereArgs: [_marker, record.operation],
    );
    await _requireNoMarker(db);
    await _step(OwnerChangeCheckpoint.markerRemoved);
    await owner.discardPreparedOwner(record.operation);
    await _step(OwnerChangeCheckpoint.credentialDiscarded);
    await DatabaseFiles.remove(_temporary(path));
    await DatabaseFiles.remove(_journal(path));
    await _step(OwnerChangeCheckpoint.journalRemoved);
  }
}

final class _OwnerChangeRecord {
  const _OwnerChangeRecord(
    this.operation,
    this.official,
    this.identity,
    this.from,
    this.to,
    this.accepted,
    this.reference,
    this.communityIdentity,
    this.community, {
    this.settled = false,
    this.needsConfirmation = false,
  });
  final String operation, identity, from, to, reference, communityIdentity;
  final _OfficialOwnerScope official;
  final _AcceptedOwnerScope accepted;
  final _CommunityOwnerScope community;
  final bool settled, needsConfirmation;

  bool sameCheckpoint(_OwnerChangeRecord other) => mapEquals(
    toJson(settled: settled)..remove('needs_confirmation'),
    other.toJson(settled: other.settled)..remove('needs_confirmation'),
  );

  _OwnerChangeRecord withOfficial(
    _OfficialOwnerScope value, {
    bool needsConfirmation = false,
  }) => _OwnerChangeRecord(
    operation,
    value,
    identity,
    from,
    to,
    accepted,
    reference,
    communityIdentity,
    community,
    settled: settled,
    needsConfirmation: needsConfirmation,
  );

  Map<String, Object?> toJson({bool settled = false}) => {
    'version': 1,
    if (needsConfirmation) 'needs_confirmation': true,
    'settled': settled,
    'operation': operation,
    'official': official.datasetKey,
    'epoch': official.epoch,
    'config': official.generation,
    'file': identity,
    'from': from,
    'to': to,
    'old_credential': accepted.reference,
    'legacy_member': accepted.legacyMember,
    'old_revision': accepted.revision,
    'new_credential': reference,
    'community_file': communityIdentity,
    'dataset': community.dataset,
    'incarnation': community.incarnation,
    'generation': community.generation,
  };

  static _OwnerChangeRecord parse(Object? value) {
    final waiting = value is Map ? value['needs_confirmation'] : null;
    if (waiting != null && waiting is! bool) {
      LocalOwnerChange._reject(OwnerChangeFailure.unavailable);
    }

    if (value
        case {
          'version': 1,
          'settled': final bool settled,
          'operation': final String id,
          'official': final String datasetKey,
          'epoch': final String epoch,
          'config': final int config,
          'file': final String file,
          'from': final String from,
          'to': final String to,
          'old_credential': final String? previous,
          'legacy_member': final String? legacy,
          'old_revision': final String? oldRevision,
          'new_credential': final String reference,
          'community_file': final String communityFile,
          'dataset': final String? dataset,
          'incarnation': final String? incarnation,
          'generation': final String? generation,
        }
        when LocalOwnerChange._uuid.hasMatch(id) &&
            LocalOwnerChange._digest.hasMatch(datasetKey) &&
            LocalOwnerChange._digest.hasMatch(reference) &&
            (previous == null || LocalOwnerChange._digest.hasMatch(previous)) &&
            config >= 0 &&
            file.isNotEmpty &&
            communityFile.isNotEmpty &&
            from != to &&
            LocalOwnerChange._memberPattern.hasMatch(from) &&
            LocalOwnerChange._memberPattern.hasMatch(to)) {
      return _OwnerChangeRecord(
        id,
        (datasetKey: datasetKey, epoch: epoch, generation: config),
        file,
        from,
        to,
        (reference: previous, legacyMember: legacy, revision: oldRevision),
        reference,
        communityFile,
        (dataset: dataset, incarnation: incarnation, generation: generation),
        settled: settled,
        needsConfirmation: waiting == true,
      );
    }
    LocalOwnerChange._reject(OwnerChangeFailure.unavailable);
  }
}
