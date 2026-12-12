import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';
import '../../services/sync_operation_admission.dart';
import '../../services/community_auth_service.dart';
import '../community_store.dart';
import '../campaign/control/legacy_adoption_intake.dart' show ReconfirmationLocalRejected;
import '../reconfirmation/reconfirmation_execution.dart';
import '../reconfirmation/reconfirmation_record.dart';
import '../gate/gate_state.dart' show communityGateFreshMaxAge;
import '../gate/access_evidence.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'auth_commit_fence.dart';
import 'shared_scope_types.dart';
import 'same_account_resolution.dart';
import 'official_account_change_completion.dart';
export 'shared_scope_types.dart';
part 'local_official_scope.dart';

/// One bounded local change receipt + unresolved remote scope references, in
/// existing meta. It is NOT another auth authority, queue or execution ledger.
const sharedScopeChangeRecordKey = 'official_account_change_shared_scope_v1';
// Existing sharing-only reason: personal collection ignores it; original shared
// writers still fail the changed access revision and canonical auth generation.
const sharedScopeAccessReason = 'reauth_required';

String _scopeStamp(Object? value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();
String _scopeOwnerFingerprint(String owner) => sha256
    .convert(utf8.encode('sr-community-account|v1|$owner'))
    .toString()
    .substring(0, 32);
String sharedScopeOwnerFingerprint(String owner) =>
    _scopeOwnerFingerprint(owner);
bool _nonempty(Object? value) => value is String && value.isNotEmpty;

const _contextScopeColumns = {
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
const _preSharingGateReasons = {
  'mode_unselected',
  'demo_mode',
  'gate:kakao_required',
};
const _contextColumns = {
  'id',
  'state',
  'inactive_reason',
  ..._contextScopeColumns,
};

bool _emptyInactiveContext(Map context) =>
    context['id'] is int &&
    context['id'] == 1 &&
    context['state'] == 'inactive' &&
    context.keys.every(_contextColumns.contains) &&
    _contextScopeColumns.every((column) => context[column] == null);

bool _unsharedContext(Map context) =>
    _emptyInactiveContext(context) &&
    (context['inactive_reason'] == null ||
        _preSharingGateReasons.contains(context['inactive_reason']) ||
        (const {
              'mode_change',
              'dataset_change',
              'database_exchange',
              'database_exchange_recovery',
            }.contains(context['inactive_reason']) &&
            _contextScopeColumns.every(context.containsKey)) ||
        context['inactive_reason'] == 'official_account_change');

Map<String, Object?>? _readSharedChangeRecord(String? raw) {
  if (raw == null) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    throw const AuthFenceWait('shared_change_record_invalid');
  }
  if (decoded is! Map ||
      decoded['v'] is! int ||
      decoded['v'] != 1 ||
      !_nonempty(decoded['change_id']) ||
      !_nonempty(decoded['target_digest']) ||
      decoded['remote_scopes'] is! List ||
      (decoded['remote_scopes'] as List).any((s) => s is! Map) ||
      !_nonempty(decoded['external_stamp']) ||
      !_nonempty(decoded['fenced_sql_stamp']) ||
      !const [
        'not_applicable',
        'pending',
        'confirmed',
      ].contains(decoded['remote_disposition'])) {
    throw const AuthFenceWait('shared_change_record_invalid');
  }
  return Map<String, Object?>.unmodifiable(decoded.cast<String, Object?>());
}

bool _blankRecordedScope(Map scope) =>
    scope.containsKey('owner') &&
    scope['owner'] == null &&
    scope.containsKey('namespace') &&
    scope['namespace'] == null &&
    scope['history'] is List &&
    (scope['history'] as List).isEmpty;

// The old writer counted the pre-login gate's empty inactive row as sharing.
// Recognize only that persisted shape and its subsequent local fences. A null
// context alone gives no evidence of why a pending scope was added.
bool _legacyUnsharedScopes(List scopes) {
  if (scopes.isEmpty) return false;
  for (final (index, value) in scopes.indexed) {
    final scope = value as Map;
    final context = scope['context'];
    // Exact length plus the allowed-key check requires every nullable column.
    if (scope.length != 4 ||
        !_blankRecordedScope(scope) ||
        context is! Map ||
        context.length != _contextColumns.length ||
        !_emptyInactiveContext(context)) {
      return false;
    }
    final reason = context['inactive_reason'];
    if (!_preSharingGateReasons.contains(reason) &&
        !(index > 0 && reason == 'official_account_change')) {
      return false;
    }
  }
  return true;
}

bool _privateOfficialReceipt(Map<String, Object?> record) {
  if (record.length != 7) return false;
  final scopes = record['remote_scopes'] as List;
  return switch (record['remote_disposition']) {
    'not_applicable' => scopes.isEmpty,
    'pending' => _legacyUnsharedScopes(scopes),
    _ => false,
  };
}

final _officialChangeId = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _officialChangeStamp = RegExp(r'^[0-9a-f]{64}$');

/// A receipt without remote obligations, tied to the official account once
/// it is configured. This describes local setup and grants no sharing access.
bool isPersonalOnlyOfficialChangeReceipt(
  String raw, {
  String? expectedTargetDigest,
}) {
  try {
    final record = _readSharedChangeRecord(raw)!;
    final targetDigest = record['target_digest'] as String;
    return _officialChangeStamp.hasMatch(targetDigest) &&
        (expectedTargetDigest == null || targetDigest == expectedTargetDigest) &&
        _privateOfficialReceipt(record) &&
        _officialChangeId.hasMatch(record['change_id'] as String) &&
        _officialChangeStamp.hasMatch(record['external_stamp'] as String) &&
        _officialChangeStamp.hasMatch(record['fenced_sql_stamp'] as String);
  } on AuthFenceWait {
    return false;
  }
}

/// Only a recorded remote obligation can enter the confirmation reader.
bool hasPendingSharedAccountChange(String? raw) {
  final change = _readSharedChangeRecord(raw);
  return change?['remote_disposition'] == 'pending' &&
      !_privateOfficialReceipt(change!);
}

/// Pin the committed denial and change receipt before ordinary sharing work.
/// The receipt remains after successful D422 recovery, so its presence alone
/// cannot distinguish a blocked device from an approved writer.
final class SharingWorkAdmission {
  const SharingWorkAdmission._(
    this._stamp,
    this._requiresReconfirmedAccess,
    this._sameAccount,
    this._completed,
    this.retainedWriter,
    this.retainedConsentRenewal,
  );
  final Map<String, Object?> _stamp;
  final bool _requiresReconfirmedAccess;
  final SameAccountResolution? _sameAccount;
  final OfficialAccountChangeCompletion? _completed;
  final RetainedWriterReconnect? retainedWriter;
  final RetainedWriterReconnect? retainedConsentRenewal;
  bool get closesAccountChangeHold => _sameAccount != null || _completed != null;

  /// Ordinary sharing writers (no D422 ReconfirmationRecord) may advance a
  /// sealed capture origin's writer tuple after live server confirmation.
  bool get allowsOrdinaryWriterOriginAdvance =>
      !_requiresReconfirmedAccess || closesAccountChangeHold;

  static Future<Map<String, Object?>> _read(DatabaseExecutor db) async => {
    for (final row in await db.query(
      'meta',
      where: 'key IN (?, ?, ?, ?, ?, ?, ?)',
      whereArgs: [
        'access_explicit_denial_v1',
        'access_denial_revision_v1',
        sharedScopeChangeRecordKey,
        reconfirmationKey,
        reapprovalProgressKey,
        sameAccountResolutionKey,
        officialAccountChangeCompletionKey,
      ],
    ))
      row['key'] as String: row['value'],
  };

  bool _matches(Map<String, Object?> next) =>
      next.length == _stamp.length &&
      next.entries.every((e) => _stamp[e.key] == e.value);

  Future<bool> _matchesCurrent(
    DatabaseExecutor db, Map<String, Object?> observed,
  ) async {
    if (!_matches(observed)) return false;
    if (!closesAccountChangeHold) return true;
    final store = CommunityStore.attached(db is Transaction ? db.database : db as Database);
    if (_completed case final completed?) {
      return await store.meta('local_dataset_id', db) == completed.newLocal &&
          await completed.matchesFence(store, db);
    }
    return _sameAccount!.matchesOriginal(store, db, beforeFirstBinding: false);
  }

  Future<bool> current(DatabaseExecutor db) async =>
      _matchesCurrent(db, await _read(db));

  /// A stale admission always stops work. A denial may supply the UI reason
  /// when the sharing records are unchanged and it does not invalidate a
  /// required reconfirmation (which requires the absence of a denial).
  Future<({bool current, String? rejection})> checkForeground(
    DatabaseExecutor db,
  ) async {
    final next = await _read(db);
    if (await _matchesCurrent(db, next)) return (current: true, rejection: null);
    final denial = next['access_explicit_denial_v1'] as String?;
    final sharingHeld =
        next[sharedScopeChangeRecordKey] != _stamp[sharedScopeChangeRecordKey] ||
        next[reconfirmationKey] != _stamp[reconfirmationKey] ||
        denial == 'official_account_change_required' ||
        _requiresReconfirmedAccess;
    return (current: false, rejection: sharingHeld ? null : denial);
  }

  static Future<SharingWorkAdmission?> read(
    CommunityStore store, {
    bool foreground = false,
    bool startSameAccountSharing = false,
  }) async {
    final stamp = await _read(store.db);
    if (stamp[reapprovalProgressKey] != null) return null;
    final denial = stamp['access_explicit_denial_v1'];
    if (denial != null &&
        (!foreground || denial == 'official_account_change_required')) {
      return null;
    }
    final raw = stamp[sharedScopeChangeRecordKey] as String?;
    var requiresReconfirmedAccess = false;
    SameAccountResolution? sameAccount;
    OfficialAccountChangeCompletion? completed;
    RetainedWriterReconnect? retainedWriter;
    RetainedWriterReconnect? retainedConsentRenewal;
    if (raw != null) {
      try {
        final change = _readSharedChangeRecord(raw)!;
        requiresReconfirmedAccess = !_privateOfficialReceipt(change);
        if (requiresReconfirmedAccess) {
          final record = await retainedReconfirmation(store);
          if (record == null) {
            completed = await OfficialAccountChangeCompletion.current(store);
            if (completed == null) sameAccount = await SameAccountResolution.readCurrent(store);
            final dataset = completed?.currentDataset ?? sameAccount?.dataset;
            if (dataset != null && (!foreground || !startSameAccountSharing) &&
                !await hasOrdinaryAccountChangeWriter(store, dataset)) {
              return null;
            }
          }
          if (sameAccount == null && completed == null) {
            final auth = CommunityAuthService.instance;
            if (record == null) return null;
            if (!await hasReconfirmedAccess(store, record, auth: auth)) {
              if (!foreground || !startSameAccountSharing) return null;
              retainedWriter = await readRetainedWriterReconnect(
                store, record, auth: auth,
              );
              if (retainedWriter == null) {
                retainedConsentRenewal = await readRetainedConsentRenewal(
                  store, record, auth: auth,
                );
              }
              if (retainedWriter == null && retainedConsentRenewal == null) {
                return null;
              }
            }
          }
        }
      } on AuthFenceWait {
        return null;
      } on FormatException {
        return null;
      } on ReconfirmationLocalRejected {
        return null;
      }
    }
    return SharingWorkAdmission._(
      stamp,
      requiresReconfirmedAccess,
      sameAccount,
      completed,
      retainedWriter,
      retainedConsentRenewal,
    );
  }
}

final class _ExternalScope {
  _ExternalScope(
    this.session,
    this.local,
    this.selection,
    this.activity,
    this.reconfirmationAccess,
  );
  final SharedSessionInspection session;
  final SharedLocalEvidence local;
  final SharedSelectionEvidence selection;
  final SharedOwnedActivity activity;
  final String? reconfirmationAccess;
  Map<String, Object?> get values => {
    'session': session.values,
    'local': local.values,
    'selection': selection.values,
    'activity': activity.name,
    if (reconfirmationAccess != null)
      'reconfirmation_access': reconfirmationAccess,
  };
}

final class _SqlScope {
  _SqlScope(
    this.auth,
    this.preparation,
    this.context,
    this.meta,
    this.changeRecord,
    this.reconfirmationReceipts,
  );
  final AuthAuthoritySnapshot? auth;
  final Map<String, Object?>? preparation, context, changeRecord;
  final Map<String, String?> meta;
  final List<Map<String, Object?>> reconfirmationReceipts;
  Map<String, Object?> get values => {
    'auth': auth?.row,
    'preparation': preparation,
    'context': context,
    'meta': meta,
    if (meta[reconfirmationKey] != null)
      'reconfirmation_receipts': reconfirmationReceipts,
  };
}

final class SharedScopeAssessment {
  SharedScopeAssessment._(
    this._reader,
    this.kind,
    this.reason,
    this._external,
    this._sql, [
    this._reconfirmedAt,
  ]);
  final SharedScopeReader _reader;
  final SharedScopeKind kind;

  /// Fixed diagnostic code only; never an exception message/session payload.
  final String? reason;
  final _ExternalScope? _external;
  final _SqlScope? _sql;
  final DateTime? _reconfirmedAt;
  SharedSessionInspection? get session => _external?.session;
  SharedLocalEvidence? get local => _external?.local;
  bool get mayQueryServer => _external?.selection.mayQueryServer ?? false;
  bool get sessionUsable => session?.kind == SharedSessionKind.usable;
  AuthPhase? get authorityPhase => _sql?.auth?.phase;
  int? get authorityGeneration => _sql?.auth?.generation;
  String? get sharedOwnerId => _sql?.auth?.ownerId ?? session?.ownerId;
  bool get authenticatedScopeMatches =>
      kind == SharedScopeKind.presentStable &&
      sessionUsable &&
      _sql?.auth?.phase == AuthPhase.stable &&
      _sql?.auth?.ownerId == session?.ownerId &&
      _sql?.auth?.loginInstance == session?.loginInstance &&
      (_sql?.context == null ||
          (_sql!.context!['state'] == 'active' &&
              _sql.context!['contributor_fingerprint'] ==
                  _scopeOwnerFingerprint(session!.ownerId!)));
  String get scopeStamp =>
      _scopeStamp({'external': _external?.values, 'sql': _sql?.values});
  bool get canPreserveReconfirmedOfficialScope {
    final at = _reconfirmedAt;
    if (at == null || !authenticatedScopeMatches) return false;
    final age = DateTime.now().difference(at);
    return !age.isNegative && age < communityGateFreshMaxAge;
  }

  bool get canPreserveOfficialScope =>
      _sql != null &&
      (_sql.changeRecord?['remote_disposition'] != 'pending' ||
          canPreserveReconfirmedOfficialScope);

  /// Returns true only when `auth_authority` is stuck in `transitioning` from
  /// THIS exact personal account change's `officialScope` execution.
  ///
  /// Native ledger safety (Opus C3 (a)):
  /// - `CampaignLedger.kt:561-568` binds `personal_destructive` permits to the
  ///   live `processEpoch`.
  /// - `auth_transition.dart:571-622` closes permit/barrier in `finally` on
  ///   exception.
  /// - `ControlRecoveryGate.kt:44` and `control_recovery_source.dart:451-456`
  ///   refuse control recovery (`personal_change_pending`) whenever personal
  ///   pending/phase exists, and `AUTH_PENDING` never uses `personal_destructive`.
  /// Therefore after a crash or exception, the native ledger has no live
  /// dependency on the `auth_authority=transitioning` SQL row.
  bool matchesOwnInterruptedOfficialScope({
    required String operationId,
    required String targetDigest,
    required String phaseFingerprint,
  }) {
    if (kind != SharedScopeKind.pending ||
        reason != 'identity_transition_pending' ||
        operationId.isEmpty ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(targetDigest)) {
      return false;
    }
    final auth = _sql?.auth;
    final external = _external;
    if (auth == null || external == null) return false;
    if (auth.phase != AuthPhase.transitioning) return false;
    if (auth.row['transition_kind'] != 'officialScope') return false;
    if (auth.pendingOpId != operationId) return false;
    final ownerId = auth.ownerId;
    final loginInstance = auth.loginInstance;
    if (!_nonempty(ownerId) || !_nonempty(loginInstance)) return false;
    // Exact canonical target_descriptor match (Neon condition 3).
    final expectedDescriptor = AuthTransitionTarget.officialScope(
      ownerId!,
      loginInstance!,
      targetDigest,
    ).descriptor;
    if (auth.row['target_descriptor'] != expectedDescriptor) return false;
    if (_scopeOwnerFingerprint(ownerId) != phaseFingerprint) return false;
    if (external.session.identityPending ||
        external.activity == SharedOwnedActivity.identityTransition ||
        external.activity == SharedOwnedActivity.destructiveUnknown) {
      return false;
    }
    return true;
  }

  /// Evaluates shared presence (including the 4 pre-checks after
  /// `personal_change_pending`: preparation mismatch, `revoke_pending`,
  /// session/authority `ownerId` mismatch, and `loginInstance` mismatch).
  ({SharedScopeKind kind, String? reason}) evaluateSharedPresence() {
    final external = _external;
    final sql = _sql;
    if (external == null || sql == null) {
      return (
        kind: SharedScopeKind.unavailable,
        reason: 'shared_scope_unavailable',
      );
    }
    return _evaluateSharedPresence(external, sql);
  }

  /// Pin the observation for a personal settings save. This grants no
  /// permission to resume or alter the shared scope.
  Future<void> requireUnchangedScope(Transaction tx) async {
    if (_sql == null ||
        !identical(tx.database, _reader.store.db) ||
        _scopeStamp((await _reader._readSql(tx)).values) !=
            _scopeStamp(_sql.values)) {
      throw const AuthFenceWait('local_scope_changed');
    }
  }

  Future<void> requirePreservedOfficialScope(Transaction tx) async {
    if (!identical(tx.database, _reader.store.db) ||
        !canPreserveOfficialScope ||
        _scopeStamp((await _reader._readSql(tx)).values) !=
            _scopeStamp(_sql!.values) ||
        (_reconfirmedAt != null &&
            (!canPreserveReconfirmedOfficialScope ||
                _external?.reconfirmationAccess !=
                    await _reader._accessStamp()))) {
      throw const AuthFenceWait('local_scope_changed');
    }
  }

  @override
  String toString() => 'SharedScopeAssessment(${kind.name})';
}

/// OWNER supplies its independently verified local owner/file/config/phase
/// snapshot. FLOW supplies its assembled selection/history observation. The
/// session reader must be strict, and known activity is local memory only.
/// No reader performs native get/bootstrap, token refresh, HTTP or mutation.
final class SharedScopeReader {
  SharedScopeReader({
    required this.store,
    required this.sessions,
    required this.readLocal,
    required this.readSelection,
    required this.readOwnedActivity,
  });
  final CommunityStore store;
  final SharedScopeSessionReader sessions;
  final Future<SharedLocalEvidence> Function() readLocal;
  final Future<SharedSelectionEvidence> Function() readSelection;
  final Future<SharedOwnedActivity> Function() readOwnedActivity;

  Future<_ExternalScope> _readExternal() async => _ExternalScope(
    await sessions.inspectSharedSessionStrict(),
    await readLocal(),
    await readSelection(),
    await readOwnedActivity(),
    null,
  );

  Future<String> _accessStamp() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return _scopeStamp([
      prefs.get(accessRevisionKey),
      prefs.get(processingIdentityKey),
      prefs.get('native_config_generation'),
    ]);
  }

  Future<SharedScopeAssessment> assess({String? preserveOfficialTarget}) async {
    try {
      final before = await _readExternal();
      final sql = await store.db.transaction(_readSql);
      final access = sql.meta[reconfirmationKey] == null
          ? null
          : await _accessStamp();
      final attested = preserveOfficialTarget == null
          ? null
          : await _preservedReconfirmation(preserveOfficialTarget, before, sql);
      final after = await _readExternal();
      if (_scopeStamp(before.values) != _scopeStamp(after.values) ||
          (access != null && access != await _accessStamp())) {
        return SharedScopeAssessment._(
          this,
          SharedScopeKind.unavailable,
          'source_changed',
          after,
          sql,
        );
      }
      final pinned = _ExternalScope(
        after.session,
        after.local,
        after.selection,
        after.activity,
        access,
      );
      return _classify(pinned, sql, reconfirmedAt: attested);
    } on Exception catch (error) {
      return SharedScopeAssessment._(
        this,
        SharedScopeKind.unavailable,
        error is AuthFenceWait ? error.code : 'source_unreadable',
        null,
        null,
      );
    }
  }

  Future<DateTime?> _preservedReconfirmation(
    String target,
    _ExternalScope external,
    _SqlScope sql,
  ) async {
    final approval = sql.meta[reconfirmationKey];
    final raw = sql.meta[sharedScopeChangeRecordKey];
    if (approval == null ||
        raw == null ||
        sql.changeRecord?['target_digest'] != target ||
        sql.changeRecord?['remote_disposition'] != 'pending' ||
        sql.auth?.phase != AuthPhase.stable ||
        external.session.kind != SharedSessionKind.usable ||
        sql.auth?.loginInstance != external.session.loginInstance ||
        sql.auth?.ownerId != external.session.ownerId ||
        sql.reconfirmationReceipts.length != 1 ||
        !external.selection.mayQueryServer) {
      return null;
    }
    final record = ReconfirmationRecord.parse(approval);
    final receipt = sql.reconfirmationReceipts.single;
    final key = receipt['key'], value = receipt['value'];
    if (record.subject['target'] != target ||
        key is! String ||
        value is! String ||
        !record.matchesOriginal(raw, key, value) ||
        !await hasReconfirmedAccess(store, record)) {
      return null;
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final proof = AccessEvidence.decode(prefs.getString(processingIdentityKey));
    final checked = proof?['last_success_at'];
    if (proof?['reconfirmation_id'] != record.confirmationId ||
        proof?['native_generation'] != external.local.configurationRevision ||
        checked is! int ||
        checked <= 0 ||
        checked > 8640000000000000) {
      return null;
    }
    return DateTime.fromMillisecondsSinceEpoch(checked);
  }

  Future<_SqlScope> _readSql(Transaction tx) async {
    final meta = <String, String?>{};
    for (final key in [
      'db_incarnation',
      'local_dataset_id',
      'work_generation',
      'access_denial_revision_v1',
      'access_explicit_denial_v1',
      'revoke_pending',
      sharedScopeChangeRecordKey,
    ]) {
      meta[key] = await store.meta(key, tx);
    }
    final approved = await store.meta(reconfirmationKey, tx);
    if (approved != null) {
      meta[reconfirmationKey] = approved;
      for (final key in [
        'source_generation',
        'creation_receipt',
        'sharing_capture_origin_v1',
      ]) {
        meta[key] = await store.meta(key, tx);
      }
    }
    final authorityTable = await tx.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='auth_authority'",
    );
    AuthAuthoritySnapshot? auth;
    if (authorityTable.isNotEmpty &&
        (await tx.query('auth_authority')).isNotEmpty) {
      final uuid = meta['db_incarnation'];
      if (!_nonempty(uuid)) {
        throw const AuthFenceWait('db_incarnation_unavailable');
      }
      final rows = await tx.query('auth_authority');
      if (rows.length != 1 || rows.single['id'] != 1) {
        throw const AuthFenceWait('auth_row_invalid');
      }
      auth = await AuthCommitFence(
        store: store,
        dbUuid: uuid!,
      ).readAuthority(tx);
      if (auth == null || auth.dbUuid != uuid) {
        throw const AuthFenceWait('auth_scope_inconsistent');
      }
    }
    final prepTable = await tx.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='auth_transition_preparation'",
    );
    Map<String, Object?>? preparation;
    if (prepTable.isNotEmpty) {
      final rows = await tx.query('auth_transition_preparation');
      if (rows.length > 1) {
        throw const AuthFenceWait('auth_preparation_invalid');
      }
      if (rows.isNotEmpty) {
        final row = rows.single;
        if (row['id'] != 1 ||
            row['producer_version'] != 1 ||
            row['auth_generation'] is! int ||
            (row['auth_generation'] as int) <= 0 ||
            !_nonempty(row['operation_id']) ||
            !_nonempty(row['descriptor']) ||
            row['db_incarnation'] != meta['db_incarnation'] ||
            auth == null) {
          throw const AuthFenceWait('auth_preparation_invalid');
        }
        preparation = Map.unmodifiable(row);
      }
    }
    final contexts = await tx.query('context');
    if (contexts.length > 1 ||
        (contexts.isNotEmpty && contexts.single['id'] != 1)) {
      throw const AuthFenceWait('context_inconsistent');
    }
    final context = contexts.isEmpty
        ? null
        : Map<String, Object?>.unmodifiable(contexts.single);
    if (context != null) {
      if (!const ['active', 'inactive'].contains(context['state'])) {
        throw const AuthFenceWait('context_inconsistent');
      }
      final bindings = [
        'dataset_key',
        'contributor_fingerprint',
        'connection_id',
        'consent_grant_id',
        'writer_epoch',
      ];
      if (bindings
              .where((key) => key != 'writer_epoch')
              .any((key) => context[key] != null && !_nonempty(context[key])) ||
          (context['writer_epoch'] != null &&
              (context['writer_epoch'] is! int ||
                  (context['writer_epoch'] as int) <= 0))) {
        throw const AuthFenceWait('context_inconsistent');
      }
      if (context['state'] == 'active' &&
          bindings.any((key) => context[key] == null)) {
        throw const AuthFenceWait('context_inconsistent');
      }
      if (context['state'] == 'active' &&
          auth?.ownerId != null &&
          context['contributor_fingerprint'] !=
              _scopeOwnerFingerprint(auth!.ownerId!)) {
        throw const AuthFenceWait('shared_scope_inconsistent');
      }
    }
    return _SqlScope(
      auth,
      preparation,
      context,
      Map.unmodifiable(meta),
      _readSharedChangeRecord(meta[sharedScopeChangeRecordKey]),
      meta[reconfirmationKey] == null
          ? const []
          : await tx.query(
              'meta',
              columns: ['key', 'value'],
              where: "key GLOB 'official_account_change_receipt:*'",
              orderBy: 'key',
            ),
    );
  }

  SharedScopeAssessment _classify(
    _ExternalScope external,
    _SqlScope sql, {
    DateTime? reconfirmedAt,
  }) {
    SharedScopeAssessment value(SharedScopeKind kind, [String? reason]) =>
        SharedScopeAssessment._(
          this,
          kind,
          reason,
          external,
          sql,
          kind == SharedScopeKind.presentStable ? reconfirmedAt : null,
        );
    if (external.session.sourceStamp.isEmpty ||
        (external.session.kind == SharedSessionKind.usable &&
            (!_nonempty(external.session.ownerId) ||
                !_nonempty(external.session.loginInstance))) ||
        external.session.kind == SharedSessionKind.unreadable ||
        external.session.kind == SharedSessionKind.invalid) {
      return value(SharedScopeKind.unavailable, 'session_unreadable');
    }
    final local = external.local;
    if ([
          _nonempty(local.memberId),
          _nonempty(local.ownerRevision),
          _nonempty(local.databasePath),
          _nonempty(local.databaseIdentity),
        ].contains(false) ||
        local.configurationRevision < 0 ||
        local.personalChangeState == PersonalChangeState.unreadable ||
        external.activity == SharedOwnedActivity.unreadable) {
      return value(SharedScopeKind.unavailable, 'local_scope_unreadable');
    }
    if (external.session.kakaoMemberId != null &&
        external.session.kakaoMemberId != local.memberId) {
      return value(SharedScopeKind.unavailable, 'shared_owner_mismatch');
    }
    final auth = sql.auth;
    if (auth?.phase == AuthPhase.transitioning ||
        auth?.pendingOpId != null ||
        external.session.identityPending ||
        external.activity == SharedOwnedActivity.identityTransition ||
        external.activity == SharedOwnedActivity.destructiveUnknown) {
      return value(SharedScopeKind.pending, 'identity_transition_pending');
    }
    if (local.personalChangeState == PersonalChangeState.pending) {
      return value(SharedScopeKind.pending, 'personal_change_pending');
    }
    final evaluated = _evaluateSharedPresence(external, sql);
    return value(evaluated.kind, evaluated.reason);
  }
}

/// Shared presence evaluation plus the 4 mandatory pre-checks (preparation
/// mismatch, `revoke_pending`, `ownerId` mismatch, `loginInstance` mismatch)
/// shared between `SharedScopeReader._classify()` and
/// `prepareLocalOfficialScopeChange()` (Neon condition 1).
({SharedScopeKind kind, String? reason}) _evaluateSharedPresence(
  _ExternalScope external,
  _SqlScope sql,
) {
  final auth = sql.auth;
  final prep = sql.preparation;
  if (prep != null &&
      (auth!.row['last_completed_op_id'] != prep['operation_id'] ||
          auth.row['last_completed_descriptor'] != prep['descriptor'] ||
          auth.row['last_completed_generation'] != prep['auth_generation']) &&
      !isPreparationSupersededByCompletedOfficialScope(auth, prep)) {
    return (
      kind: SharedScopeKind.pending,
      reason: 'identity_preparation_pending',
    );
  }
  if (sql.meta['revoke_pending'] != null) {
    return (
      kind: SharedScopeKind.pending,
      reason: 'identity_cleanup_pending',
    );
  }
  if (external.session.ownerId != null &&
      auth?.ownerId != null &&
      external.session.ownerId != auth!.ownerId) {
    return (
      kind: SharedScopeKind.unavailable,
      reason: 'shared_scope_inconsistent',
    );
  }
  if (external.session.kind == SharedSessionKind.usable &&
      auth?.phase == AuthPhase.stable &&
      external.session.loginInstance != auth!.loginInstance) {
    return (
      kind: SharedScopeKind.unavailable,
      reason: 'shared_scope_inconsistent',
    );
  }
  final local = external.local;
  final relatedHistory = external.session.history
      .where(
        (history) =>
            history.localMemberId == null ||
            history.localMemberId == local.memberId ||
            history.accountFingerprint ==
                sql.context?['contributor_fingerprint'],
      )
      .isNotEmpty;
  final context = sql.context;
  final record = sql.changeRecord;
  final present =
      auth != null ||
      (context != null && !_unsharedContext(context)) ||
      external.session.hasSession ||
      external.session.bindingPresent ||
      relatedHistory ||
      (record != null && !_privateOfficialReceipt(record)) ||
      external.activity == SharedOwnedActivity.ordinary;
  if (!present && external.selection.hadValidConsent) {
    return (
      kind: SharedScopeKind.unavailable,
      reason: 'sharing_history_inconsistent',
    );
  }
  return (
    kind: present
        ? SharedScopeKind.presentStable
        : SharedScopeKind.provenAbsent,
    reason: null,
  );
}

bool isPreparationSupersededByCompletedOfficialScope(
  AuthAuthoritySnapshot auth,
  Map<String, Object?> prep,
) {
  final prepGen = prep['auth_generation'];
  final completedGen = auth.row['last_completed_generation'];
  final completedDescriptor = auth.row['last_completed_descriptor'];
  final ownerId = auth.ownerId;
  final loginInstance = auth.loginInstance;
  if (prepGen is! int ||
      completedGen is! int ||
      prepGen >= completedGen ||
      !_nonempty(completedDescriptor) ||
      !_nonempty(ownerId) ||
      !_nonempty(loginInstance)) {
    return false;
  }
  if (prep['descriptor'] !=
      AuthTransitionTarget.login(ownerId!, loginInstance!).descriptor) {
    return false;
  }
  try {
    final decoded = jsonDecode(completedDescriptor as String);
    if (decoded is! Map ||
        decoded['v'] != 1 ||
        decoded['kind'] != AuthTransitionKind.officialScope.name ||
        decoded['phase'] != authPhaseName(AuthPhase.stable) ||
        decoded['owner'] != ownerId ||
        decoded['login'] != loginInstance ||
        decoded['scope'] is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(decoded['scope'] as String)) {
      return false;
    }
    return completedDescriptor ==
        AuthTransitionTarget.officialScope(
          ownerId,
          loginInstance,
          decoded['scope'] as String,
        ).descriptor;
  } on FormatException {
    return false;
  }
}

/// Read the dataset and work generation in the same snapshot that establishes
/// whether a phone can change its local owner without inheriting shared work.
Future<({String? dataset, String? incarnation, String? generation})>
requirePrivateOwnerChangeScope(
  CommunityStore store,
  DatabaseExecutor db, {
  String? ownLease,
}) async {
  for (final key in ['sharing_capture_origin_v1', 'revoke_pending']) {
    if (await store.meta(key, db) != null) {
      throw const AuthFenceWait('owner_change_shared_history');
    }
  }
  final record = _readSharedChangeRecord(
    await store.meta(sharedScopeChangeRecordKey, db),
  );
  if (record != null && !_privateOfficialReceipt(record)) {
    throw const AuthFenceWait('owner_change_shared_history');
  }
  final collection = await db.query(
    'meta',
    columns: ['key'],
    where: 'key LIKE ?',
    whereArgs: ['share_full_sync:v1:%'],
    limit: 1,
  );
  if (collection.isNotEmpty) {
    throw const AuthFenceWait('owner_change_shared_history');
  }
  final context = await db.query('context');
  if (context.length > 1 || context.any((row) => !_emptyInactiveContext(row))) {
    throw const AuthFenceWait('owner_change_shared_history');
  }
  final schema = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type='table'",
  );
  final tables = schema.map((row) => row['name']).toSet();
  if (!tables.containsAll({
    'meta',
    'context',
    'source_journal',
    'outbox',
    'server_completed',
    'schedule_runs',
    'upload_runs',
    'leases',
    'rebuild_jobs',
  })) {
    throw const AuthFenceWait('owner_change_unreadable');
  }
  if (record?['remote_disposition'] == 'pending' &&
      tables.contains('auth_authority') &&
      (await db.query('auth_authority', limit: 1)).isNotEmpty) {
    throw const AuthFenceWait('owner_change_shared_history');
  }
  for (final table in [
    'source_journal',
    'outbox',
    'server_completed',
    'schedule_runs',
    'v3_source_cursor',
    'v3_source_queue',
    'v3_client_state',
    'legacy_outbox_handoff',
    'legacy_outbox_handoff_items',
    'legacy_outbox_history',
    'legacy_outbox_disposition',
    'legacy_outbox_resolution',
    'auth_transition_preparation',
  ]) {
    if (tables.contains(table) &&
        (await db.query(table, limit: 1)).isNotEmpty) {
      throw const AuthFenceWait('owner_change_shared_history');
    }
  }
  if ((await db.query(
        'upload_runs',
        columns: ['run_id'],
        where: "result IN ('running','success','partial')",
        limit: 1,
      )).isNotEmpty ||
      (await db.query(
        'rebuild_jobs',
        columns: ['run_id'],
        where: "state NOT IN ('completed','completed_with_gaps','abandoned')",
        limit: 1,
      )).isNotEmpty) {
    throw const AuthFenceWait('owner_change_busy');
  }
  final leases = await db.query(
    'leases',
    where: 'until > ?',
    whereArgs: [isoUtc(DateTime.now())],
  );
  // 강제 종료한 프로세스가 남긴 임대는 막지 않는다. 소유자 생존 판정은
  // `LeaseLiveness` 한 곳에서만 하며, dead로 확정된 소유자의 행만 뺀다.
  // alive와 unknown(옛 형식 uuid 포함)은 지금처럼 막는다 — 살아 있는
  // 소유자의 임대를 가로채지 않는 것이 첫째 조건이다.
  if (leases.any((row) {
    final owner = row['owner'];
    // 형식이 깨진 소유자는 판정하지 않고 지금처럼 막는다(unknown과 같은 취급).
    if (owner is String && store.isLeaseOwnerDead(owner)) return false;
    return row['name'] != 'personal_sync' || owner != ownLease;
  })) {
    throw const AuthFenceWait('owner_change_busy');
  }
  return (
    dataset: await store.meta('local_dataset_id', db),
    incarnation: await store.meta('db_incarnation', db),
    generation: await store.meta('work_generation', db),
  );
}
