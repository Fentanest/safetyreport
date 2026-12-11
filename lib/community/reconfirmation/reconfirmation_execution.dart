import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../../services/app_prefs_keys.dart';
import '../../services/community_auth_service.dart';
import '../../services/file_storage.dart';
import '../../services/local_db_service.dart';
import '../../services/runner_legacy_transfer_evidence.dart';
import '../../services/sqlite_connection.dart';
import '../auth/auth_commit_fence.dart';
import '../campaign/control/ownership.dart';
import '../campaign/control/legacy_adoption.dart';
import '../campaign/control/legacy_adoption_gateway.dart';
import '../campaign/control/legacy_adoption_intake.dart';
import '../campaign/control/legacy_owner_scope.dart';
import '../community_store.dart';
import '../creation_scope_record.dart';
import '../gate/community_account_client.dart';
import '../gate/access_evidence.dart';
import '../gate/gate_state.dart' show datasetKeyForOfficialId;
import '../notify/user_action_notifier.dart';
import '../installation_identity_port.dart';
import 'reconfirmation_record.dart';

/// The 60-second freshness decision of [ReconfirmationExecution.fresh], kept
/// as a free function so the injected-clock boundary is testable without a
/// live execution. Production callers pass `DateTime.now` and the status age
/// stays on the reader's monotonic `Stopwatch`.
@visibleForTesting
bool reconfirmationExecutionIsFresh({
  required ReconfirmationAuthProof? proof,
  required DateTime Function() now,
}) => proof != null &&
    reconfirmationEvidenceIsFresh(
      age: proof.status.age,
      expiresAt: proof.expiresAt,
      now: now(),
    );

/// Authority to recheck one confirmed attempt. Neither the row nor the
/// result of a network call independently grants a native or upload permit.
final class ReconfirmationExecution {
  ReconfirmationExecution._({
    required this.record,
    required this.personal,
    required this.shared,
    required this.sharedIdentity,
    required this.username,
    required this.reader,
    required this.transfer,
    required this.scopeRoot,
    DateTime Function()? now,
  }) : _now = now;

  static final _zone = Object();
  static ReconfirmationExecution? get current =>
      Zone.current[_zone] as ReconfirmationExecution?;

  final ReconfirmationRecord record;
  final String personal, shared, sharedIdentity, username;
  final OwnerLegacyIntakeReader reader;
  final LegacyTransferEvidenceSource transfer;
  final String? scopeRoot;

  /// Test seam only. `null` keeps production freshness on the status reader's
  /// monotonic clock. A test that injects a clock controls both the 60-second
  /// evidence age and the server `server_time` comparison.
  final DateTime Function()? _now;

  @visibleForTesting
  set proofForTest(ReconfirmationAuthProof? proof) => _proof = proof;

  ReconfirmationAuthProof? _proof;

  bool get fresh =>
      reconfirmationExecutionIsFresh(proof: _proof, now: _now ?? DateTime.now);

  /// Read the real original slot and key before a restart can reuse it.
  static Future<ReconfirmationExecution> open({
    required String shared,
    required ReconfirmationRecord record,
    String? scopeRoot,
    OwnerLegacyIntakeReader reader = const OwnerLegacyIntakeReader(),
    LegacyTransferEvidenceSource transfer = const MainProcessTransferEvidence(),
    DateTime Function()? now,
  }) async {
    final path = await CreationScopeRecord.canonicalizeOwnerDb(shared);
    final personal = await CreationScopeRecord.canonicalizeOwnerDb(
      reader.personalDbPath ?? await LocalDbService.getDbPath(),
    );
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final username = prefs.getString(AppPrefsKeys.standaloneUsername);
    if (username == null || username.trim().isEmpty) {
      throw const AuthFenceWait('reconfirmation_changed');
    }
    return ReconfirmationExecution._(
      record: record,
      personal: personal,
      shared: path,
      sharedIdentity: await DatabaseFiles.identity(File(path)),
      username: username,
      reader: reader,
      transfer: transfer,
      scopeRoot: scopeRoot,
      now: now,
    );
  }

  Future<T> run<T>(Future<T> Function() body) =>
      runZoned(body, zoneValues: {_zone: this});

  OwnerLegacyIntakeReader get ownerReader => OwnerLegacyIntakeReader(
    personalDbPath: personal,
    documentsDir: reader.documentsDir,
    accountRecoveryRoot: reader.accountRecoveryRoot,
    authConfig:
        reader.authConfig ?? CommunityAuthService.configuredProvider?.config,
    reconfirmation: this,
  );

  Future<T> protectPersonal<T>(Future<T> Function() effect) =>
      LocalDbService.withStorageExchange(personal, effect);

  Future<String?> readPersonalMember() =>
      reader.readReconfirmationMember(personal);

  Future<void> requireBound(String? db) async {
    final native = await OwnershipBroker.engine.controlTransport().status();
    if (db == null ||
        native['code'] != 'Ready' ||
        native['boundDbUuid'] != db) {
      throw const AuthFenceWait('reconfirmation_native_not_ready');
    }
  }

  Future<ReconfirmationProgress> progress() =>
      ReconfirmationProgress.read(record, shared, scopeRoot: scopeRoot);

  Future<ReconfirmationLocalSnapshot> validate({
    bool allowActive = false,
    bool requireFresh = true,
    bool allowConfirmed = false,
  }) async {
    const refused = AuthFenceWait('reconfirmation_changed');
    if (requireFresh && !fresh || !await record.verify()) throw refused;
    final f6 = await transfer.read(shared);
    if (f6.judgment != LegacyTransferJudgment.notTransferred ||
        f6.quarantine is! NoQuarantineManifest) {
      throw refused;
    }
    final install = await InstallationIdentityPort.inspectExisting();
    if (install is! InstallationIdentityPresent ||
        await DatabaseFiles.identity(File(shared)) != sharedIdentity) {
      throw refused;
    }
    final pin = await reconfirmationChannel.invokeMethod<String>(
      'readReconfirmationOriginPin',
    );
    if (pin != record.subject['native_pin']) throw refused;
    final phase = await progress();
    final snapshot = await reader.readReconfirmation(
      shared,
      personal,
      username,
      progress: phase,
      allowActive: allowActive,
      allowConfirmed: allowConfirmed,
    );
    if (!record.matchesFiles(
          installation: install.installId,
          filesDigest: reconfirmationFilesDigest(
            install.installId,
            personal,
            snapshot.personalIdentity,
            shared,
            sharedIdentity,
          ),
        ) ||
        !record.matchesSnapshot(
          login: snapshot.loginDigest,
          external: snapshot.externalDigest,
          sql: snapshot.sql.digest,
          legacySql: snapshot.sql.legacyDigest,
          previousSql: snapshot.sql.previousDigest,
          previousNoticeSql: snapshot.sql.previousNoticeDigest,
          previousExternal: snapshot.previousExternalDigest,
        legacyExternal: snapshot.legacyExternalDigest,
        ) ||
        (requireFresh && !fresh)) {
      throw refused;
    }
    return snapshot;
  }

  Future<void> checkSql(
    DatabaseExecutor db,
    ReconfirmationLocalSnapshot snapshot,
    ReconfirmationProgress phase, {
    bool allowActive = false,
    bool allowConfirmed = false,
  }) async {
    if (!fresh ||
        await DatabaseFiles.identity(File(shared)) != sharedIdentity ||
        await DatabaseFiles.identity(File(personal)) !=
            snapshot.personalIdentity) {
      throw const AuthFenceWait('reconfirmation_changed');
    }
    final actual = await reader.readReconfirmationSql(
      db,
      login: snapshot.login,
      dataset: snapshot.sql.binding.dataset,
      target: snapshot.sql.subject['target'] as String,
      progress: phase,
      allowActive: allowActive,
      allowConfirmed: allowConfirmed,
    );
    if (actual.digest != snapshot.sql.digest || !fresh) {
      throw const AuthFenceWait('reconfirmation_changed');
    }
  }

  Future<void> requireOriginalContext(Transaction tx) async {
    final store = CommunityStore.attached(tx.database);
    final rawFence = await store.meta(reconfirmationFenceKey, tx);
    final key = '$reconfirmationReceiptPrefix${record.original['operation_id']}';
    final rawReceipt = await store.meta(key, tx);
    const changed = AuthFenceWait('reconfirmation_changed');
    if (!fresh ||
        rawFence == null ||
        rawReceipt == null ||
        await store.meta(reconfirmationKey, tx) != record.encoded ||
        await store.meta('access_explicit_denial_v1', tx) !=
            record.denialReason ||
        !record.matchesOriginal(rawFence, key, rawReceipt)) {
      throw changed;
    }
    final remote = ((jsonDecode(rawFence) as Map)['remote_scopes'] as List).single
        as Map;
    final effect = ((jsonDecode(rawReceipt) as Map)['effects'] as List).single
        as Map;
    final stored = {
      ...effect['after'] as Map,
      'inactive_reason': reconfirmationInactiveReason(record.denialReason),
    };
    if (reconfirmationDigest('scope', [remote, stored]) !=
            record.original['scope'] ||
        !matchesReconfirmationContext(
          await store.context(tx),
          before: remote['context'] as Map,
          stored: stored,
          allowActive: true,
        ) ||
        !fresh) {
      throw changed;
    }
  }

  bool permits(LegacyOwnerLogin login, ReconfirmationBinding binding) =>
      record.subject['login'] ==
          reconfirmationDigest('login', [
            login.owner,
            login.member,
            login.connectedAt,
            null,
            login.project,
            login.sessionId,
          ]) &&
      record.subject['dataset'] == binding.dataset &&
      (record.fields['server'] as Map)['connection'] ==
          reconfirmationDigest('connection', binding.connection);

  Future<ReconfirmationAuthProof> readFresh(
    CommunityAuthService auth,
    ReconfirmationLocalSnapshot snapshot, {
    required Future<bool> Function() isCurrent,
  }) async {
    final proof = await auth.readReconfirmationStatus(
      login: snapshot.login,
      existingApproval: this,
      binding: snapshot.sql.binding,
      current: isCurrent,
      now: _now,
    );
    final stored = record.fields['server'] as Map;
    if (stored['origin'] !=
            reconfirmationDigest('origin', proof.status.origin) ||
        proof.status.serverTime.isBefore(
          DateTime.parse(stored['server_time'] as String),
        ) ||
        !await proof.sessionCurrent()) {
      throw const AuthFenceWait('reconfirmation_status_changed');
    }
    _proof = proof;
    return proof;
  }
}

Future<ReconfirmationRecord?> readRetainedReconfirmation(String shared) async {
  final db = await openAppDatabase(
    shared,
    readOnly: true,
    singleInstance: false,
  );
  try {
    return await retainedReconfirmation(CommunityStore.attached(db));
  } finally {
    await db.close();
  }
}

/// This guard is also used by ordinary gate entries before they can register
/// or rebind a connection. Apparent cached success is never used to bootstrap.
Future<ReconfirmationRecord?> retainedReconfirmation(
  CommunityStore store,
) async {
  final raw = await store.meta(reconfirmationKey);
  if (raw == null) return null;
  final fence = await store.meta(reconfirmationFenceKey);
  if (fence == null) return null;
  final record = ReconfirmationRecord.parse(raw);
  final change = jsonDecode(fence);
  if (change is Map && change['change_id'] != record.original['change_id']) {
    return null; // a later, independently guarded account change
  }
  return record;
}

String? reconfirmationPendingTag(
  AuthAuthoritySnapshot? row,
  ReconfirmationRecord record,
  String owner,
) {
  if (row?.phase != AuthPhase.transitioning ||
      row?.pendingOpId != record.confirmationId ||
      row?.generation != 1 ||
      row?.ownerId != null ||
      row?.loginInstance != null) {
    return null;
  }
  final raw = row!.row['target_descriptor'];
  final descriptor = raw is String ? jsonDecode(raw) : null;
  final tag = descriptor is Map ? descriptor['login'] : null;
  if (tag is! String ||
      !reconfirmationUuid.hasMatch(tag) ||
      AuthTransitionTarget.login(owner, tag).descriptor != raw) {
    return null;
  }
  return tag;
}

typedef _CompletedReconfirmation = ({
  String database,
  String local,
  String personalPath,
  String owner,
  String login,
  Map oldContext,
});

Future<_CompletedReconfirmation?> _readCompletedReconfirmation(
  CommunityStore store,
  ReconfirmationRecord record,
  SharedPreferences prefs,
  CommunityAuthService auth, {
  bool allowWriterSupersededDenial = false,
  bool allowConsentRenewalDenial = false,
}) async {
  if (prefs.getString(AppPrefsKeys.appMode) != 'standalone' ||
      prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true ||
      prefs.getBool(AppPrefsKeys.communityOwnerQuarantined) == true) {
    return null;
  }
  final official = prefs.getString(AppPrefsKeys.standaloneUsername)?.trim();
  final denial = await store.meta('access_explicit_denial_v1');
  final allowedDenial =
      (allowWriterSupersededDenial && denial == 'writer_superseded') ||
      (allowConsentRenewalDenial &&
          (denial == 'consent_required' || denial == 'consent_outdated'));
  if (official == null ||
      official.isEmpty ||
      datasetKeyForOfficialId(official) != record.subject['dataset'] ||
      await store.meta(reapprovalProgressKey) != null ||
      (denial != null && !allowedDenial) ||
      await store.meta('revoke_pending') != null) {
    return null;
  }
  final database = await store.meta('db_incarnation');
  final local = await store.meta('local_dataset_id');
  if (database == null ||
      local == null ||
      local != record.subject['local_dataset'] ||
      record.subject['work_generation'] !=
          await store.meta('work_generation') ||
      record.subject['source_generation'] !=
          await store.meta('source_generation') ||
      !await record.verify()) {
    return null;
  }
  final shared = await CreationScopeRecord.canonicalizeOwnerDb(store.path);
  final personal = await CreationScopeRecord.canonicalizeOwnerDb(
    await LocalDbService.getDbPath(),
  );
  final install = await InstallationIdentityPort.inspectExisting();
  if (install is! InstallationIdentityPresent ||
      !record.matchesFiles(
        installation: install.installId,
        filesDigest: reconfirmationFilesDigest(
          install.installId,
          personal,
          await DatabaseFiles.identity(File(personal)),
          shared,
          await DatabaseFiles.identity(File(shared)),
        ),
      )) {
    return null;
  }
  final phase = await ReconfirmationProgress.read(
    record,
    shared,
    scopeRoot: store.creationScopeRoot,
  );
  if (!phase.activated || phase.database != database) return null;
  final creationReceipt = await store.meta('creation_receipt');
  if (creationReceipt == null) return null;
  phase.checkCreationSql({
    'creation_receipt': creationReceipt,
    'db_incarnation': database,
  });
  final receiptKey =
      '$reconfirmationReceiptPrefix${record.original['operation_id']}';
  final rawFence = await store.meta(reconfirmationFenceKey);
  final rawReceipt = await store.meta(receiptKey);
  if (rawFence == null ||
      rawReceipt == null ||
      !record.matchesOriginal(rawFence, receiptKey, rawReceipt)) {
    return null;
  }
  final authority = await AuthCommitFence(
    store: store,
    dbUuid: database,
  ).readAuthority();
  final login = await auth.externalAuthSession();
  final member = await auth.sessionKakaoId();
  if (authority?.phase != AuthPhase.stable ||
      authority?.generation != 1 ||
      authority?.row['last_completed_op_id'] != record.confirmationId ||
      login?.usable != true ||
      login?.ownerId == null ||
      login?.loginInstance == null ||
      authority?.ownerId != login?.ownerId ||
      authority?.loginInstance != login?.loginInstance ||
      !await auth.matchesReconfirmationSession(record) ||
      member == null ||
      member !=
          await const OwnerLegacyIntakeReader().readReconfirmationMember(
            personal,
          )) {
    return null;
  }
  final restored = jsonDecode(rawFence) as Map;
  final oldContext =
      ((restored['remote_scopes'] as List).single as Map)['context'] as Map;
  return (
    database: database,
    local: local,
    personalPath: personal,
    owner: login!.ownerId!,
    login: login.loginInstance!,
    oldContext: oldContext,
  );
}

/// Identity of a completed D422 writer held for reconnect. `grant` is the grant
/// recorded locally for the hold; the reconnect outbox is prepared with the
/// fresh grant from the live status (`_prepareWriterReconnect`,
/// community_gate.dart), not with this value. `originalGrant` is the grant
/// sealed with the initial D422 approval; when the live grant stays at that
/// first value a reconnect must not move the local capture origin.
typedef RetainedWriterReconnect = ({
  String grant,
  String originalGrant,
  String dataset,
  String fingerprint,
  String confirmationId,
});

Future<RetainedWriterReconnect?> readRetainedWriterReconnect(
  CommunityStore store,
  ReconfirmationRecord record, {
  required CommunityAuthService auth,
}) async {
  final context = await store.context();
  final denial = await store.meta('access_explicit_denial_v1');
  final reason = context?['inactive_reason'];
  // The preference is a display mirror. A reconnect starts only from the
  // durable context written by the foreground or headless writer rejection.
  final foregroundSuperseded =
      denial == null &&
      (reason == 'writer:writer_superseded' ||
          reason == 'writer:connection_superseded');
  final headlessSuperseded =
      reason == 'gate:writer_superseded' && denial == 'writer_superseded';
  if (context?['state'] != 'inactive' ||
      !(foregroundSuperseded || headlessSuperseded)) {
    return null;
  }
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  try {
    final identity = await _readCompletedReconfirmation(
      store,
      record,
      prefs,
      auth,
      allowWriterSupersededDenial: headlessSuperseded,
    );
    if (identity == null ||
        await store.meta('access_explicit_denial_v1') != denial ||
        jsonEncode(await store.context()) != jsonEncode(context)) {
      return null;
    }
    final dataset = record.subject['dataset'] as String;
    final fingerprint = identity.oldContext['contributor_fingerprint'];
    final originalGrant = identity.oldContext['consent_grant_id'];
    final currentGrant = context?['consent_grant_id'];
    final grant =
        context?['dataset_key'] == dataset &&
            context?['contributor_fingerprint'] == fingerprint &&
            currentGrant is String &&
            currentGrant.trim().isNotEmpty
        ? currentGrant
        : identity.oldContext['consent_grant_id'];
    return grant is String &&
            grant.trim().isNotEmpty &&
            originalGrant is String &&
            originalGrant.trim().isNotEmpty &&
            fingerprint is String &&
            fingerprint.trim().isNotEmpty
        ? (
            grant: grant,
            originalGrant: originalGrant,
            dataset: dataset,
            fingerprint: fingerprint,
            confirmationId: record.confirmationId,
          )
        : null;
  } on ReconfirmationLocalRejected {
    return null;
  } on AuthFenceWait {
    return null;
  } on FormatException {
    return null;
  }
}

/// Completed D422 writer whose active sharing was paused by a consent gate
/// recorded locally as `gate:consent_required`/`gate:consent_outdated`. That
/// row does not prove the server only needs renewal: a server `revoked` answer
/// also lands here when this phone has no same-member `last_g1` record, so
/// re-consent and a fresh server confirmation are still required.
Future<RetainedWriterReconnect?> readRetainedConsentRenewal(
  CommunityStore store,
  ReconfirmationRecord record, {
  required CommunityAuthService auth,
}) async {
  final context = await store.context();
  final denial = await store.meta('access_explicit_denial_v1');
  final reason = context?['inactive_reason'];
  final consentOutdated =
      (reason == 'gate:consent_required' && denial == 'consent_required') ||
      (reason == 'gate:consent_outdated' && denial == 'consent_outdated');
  if (context?['state'] != 'inactive' || !consentOutdated) {
    return null;
  }
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  if (prefs.getBool(UserActionNotifier.prefsWriterSuperseded) == true) {
    return null;
  }
  try {
    final identity = await _readCompletedReconfirmation(
      store,
      record,
      prefs,
      auth,
      allowConsentRenewalDenial: true,
    );
    if (identity == null ||
        await store.meta('access_explicit_denial_v1') != denial ||
        jsonEncode(await store.context()) != jsonEncode(context)) {
      return null;
    }
    final dataset = record.subject['dataset'] as String;
    final fingerprint = identity.oldContext['contributor_fingerprint'];
    final originalGrant = identity.oldContext['consent_grant_id'];
    final currentGrant = context?['consent_grant_id'];
    final grant =
        context?['dataset_key'] == dataset &&
            context?['contributor_fingerprint'] == fingerprint &&
            currentGrant is String &&
            currentGrant.trim().isNotEmpty
        ? currentGrant
        : identity.oldContext['consent_grant_id'];
    return grant is String &&
            grant.trim().isNotEmpty &&
            originalGrant is String &&
            originalGrant.trim().isNotEmpty &&
            fingerprint is String &&
            fingerprint.trim().isNotEmpty
        ? (
            grant: grant,
            originalGrant: originalGrant,
            dataset: dataset,
            fingerprint: fingerprint,
            confirmationId: record.confirmationId,
          )
        : null;
  } on ReconfirmationLocalRejected {
    return null;
  } on AuthFenceWait {
    return null;
  } on FormatException {
    return null;
  }
}

const _sharedContextIdentity = {
  'contributor_fingerprint',
  'dataset_key',
  'source_app',
  'source_mode',
};

bool _sameWriter(Map? a, Map? b) =>
    a != null &&
    b != null &&
    a['connection_id'] == b['connection_id'] &&
    a['writer_epoch'] == b['writer_epoch'];

/// The original approved writer keeps its proof rules. A later writer needs
/// live status evidence for its own connection, alongside the sealed approval.
Future<bool> hasReconfirmedAccess(
  CommunityStore store,
  ReconfirmationRecord record, {
  bool requireCaptureOrigin = true,
  CommunityAuthService? auth,
}) async {
  auth ??= CommunityAuthService.configuredProvider;
  if (auth == null) return false;
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  if (prefs.getBool(UserActionNotifier.prefsWriterSuperseded) == true) {
    return false;
  }
  final context = await store.activeContext();
  if (context == null) return false;
  final identity = await _readCompletedReconfirmation(
    store,
    record,
    prefs,
    auth,
  );
  if (identity == null ||
      context['dataset_key'] != record.subject['dataset'] ||
      _sharedContextIdentity.any(
        (key) => context[key] != identity.oldContext[key],
      )) {
    return false;
  }
  final originalWriter =
      _sameWriter(context, identity.oldContext) &&
      (record.fields['server'] as Map)['connection'] ==
          reconfirmationDigest('connection', context['connection_id']);
  if (originalWriter) {
    final proof = AccessEvidence.decode(prefs.getString(processingIdentityKey));
    final saved = proof?['context'];
    if (proof?['reconfirmation_id'] != record.confirmationId ||
        proof?['upload_verified'] != true ||
        proof?['access_revision'] !=
            (prefs.getString(accessRevisionKey) ?? '0') ||
        proof?['native_generation'] !=
            (prefs.getInt('native_config_generation') ?? 0) ||
        proof?['reconfirmation_denial'] !=
            (await store.meta('access_denial_revision_v1') ?? '0') ||
        proof?['database'] != identity.database ||
        proof?['local'] != identity.local ||
        proof?['login'] != identity.login ||
        saved is! Map ||
        !contextFields.every((key) => saved[key] == context[key])) {
      return false;
    }
  } else {
    final connection = context['connection_id'];
    final epoch = context['writer_epoch'];
    if (connection is! String ||
        connection.isEmpty ||
        connection == identity.oldContext['connection_id'] ||
        epoch is! int ||
        epoch < 1) {
      return false;
    }
    final binding = await AccessBinding.current(
      store,
      prefs,
      auth: auth,
      namespace: projectNamespace(auth.config.supabaseUrl),
      dbOwner: () => const OwnerLegacyIntakeReader().readReconfirmationMember(
        identity.personalPath,
      ),
    );
    if (binding == null ||
        binding.context['state'] != 'active' ||
        !contextFields.every((key) => binding.context[key] == context[key]) ||
        binding.dataset != record.subject['dataset'] ||
        binding.database != identity.database ||
        binding.local != identity.local ||
        binding.login != identity.login ||
        binding.sessionOwnerId != identity.owner ||
        await AccessEvidence(store, prefs).rejection() != null) {
      return false;
    }
    final proof = AccessEvidence.decode(prefs.getString(processingIdentityKey));
    final saved = proof?['context'];
    // Admission must let status refresh a known writer. The send path checks
    // status pending and proof age independently with AccessEvidence.valid.
    if (proof == null ||
        proof['version'] != 1 ||
        proof['identity'] != binding.identity ||
        proof['owner'] != binding.owner ||
        proof['upload_verified'] != true ||
        proof['access_revision'] !=
            (prefs.getString(accessRevisionKey) ?? '0') ||
        proof['native_generation'] !=
            (prefs.getInt('native_config_generation') ?? 0) ||
        proof['database'] != identity.database ||
        proof['local'] != identity.local ||
        proof['login'] != identity.login ||
        saved is! Map ||
        !contextFields.every((key) => saved[key] == binding.context[key]) ||
        (proof['reconfirmation_id'] != null &&
            proof['reconfirmation_id'] != record.confirmationId) ||
        (proof['reconfirmation_denial'] != null &&
            proof['reconfirmation_denial'] !=
                (await store.meta('access_denial_revision_v1') ?? '0')) ||
        proof['last_success_at'] is! int) {
      return false;
    }
  }
  if (!requireCaptureOrigin) return true;
  final origin = jsonDecode(
    await store.meta('sharing_capture_origin_v1') ?? 'null',
  );
  return origin is Map &&
      origin['owner_id'] == identity.owner &&
      origin['grant_id'] == context['consent_grant_id'] &&
      origin['db_incarnation'] == identity.database &&
      (_sameWriter(origin, context) ||
          (!originalWriter && _sameWriter(origin, identity.oldContext))) &&
      (originalWriter ||
          (origin['dataset_key'] == record.subject['dataset'] &&
              origin['local_dataset_id'] == identity.local));
}
