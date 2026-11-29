import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
import '../installation_identity_port.dart';
import 'reconfirmation_record.dart';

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
  });

  static final _zone = Object();
  static ReconfirmationExecution? get current =>
      Zone.current[_zone] as ReconfirmationExecution?;

  final ReconfirmationRecord record;
  final String personal, shared, sharedIdentity, username;
  final OwnerLegacyIntakeReader reader;
  final LegacyTransferEvidenceSource transfer;
  final String? scopeRoot;
  ReconfirmationAuthProof? _proof;

  bool get fresh {
    final proof = _proof;
    return proof != null &&
        reconfirmationEvidenceIsFresh(
          age: proof.status.age,
          expiresAt: proof.expiresAt,
          now: DateTime.now(),
        );
  }

  /// Read the real original slot and key before a restart can reuse it.
  static Future<ReconfirmationExecution> open({
    required String shared,
    required ReconfirmationRecord record,
    String? scopeRoot,
    OwnerLegacyIntakeReader reader = const OwnerLegacyIntakeReader(),
    LegacyTransferEvidenceSource transfer = const MainProcessTransferEvidence(),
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

/// A settled approval can leave the ordinary upload pump in charge. The
/// authority and revision still have to match, independently of the cache age.
Future<bool> hasReconfirmedAccess(
  CommunityStore store,
  ReconfirmationRecord record, {
  bool requireCaptureOrigin = true,
  CommunityAuthService? auth,
}) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.reload();
  final proof = AccessEvidence.decode(prefs.getString(processingIdentityKey));
  if (proof?['reconfirmation_id'] != record.confirmationId ||
      await store.meta(reapprovalProgressKey) != null ||
      proof?['upload_verified'] != true ||
      proof?['access_revision'] !=
          (prefs.getString(accessRevisionKey) ?? '0') ||
      proof?['native_generation'] !=
          (prefs.getInt('native_config_generation') ?? 0) ||
      proof?['reconfirmation_denial'] !=
          (await store.meta('access_denial_revision_v1') ?? '0') ||
      await store.meta('access_explicit_denial_v1') != null ||
      await store.meta('revoke_pending') != null) {
    return false;
  }
  final database = await store.meta('db_incarnation');
  if (database == null ||
      proof?['database'] != database ||
      proof?['local'] != await store.meta('local_dataset_id') ||
      record.subject['local_dataset'] != proof?['local'] ||
      record.subject['work_generation'] !=
          await store.meta('work_generation') ||
      record.subject['source_generation'] !=
          await store.meta('source_generation') ||
      !await record.verify()) {
    return false;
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
    return false;
  }
  final phase = await ReconfirmationProgress.read(
    record,
    shared,
    scopeRoot: store.creationScopeRoot,
  );
  if (!phase.activated || phase.database != database) return false;
  final creationReceipt = await store.meta('creation_receipt');
  if (creationReceipt == null) return false;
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
    return false;
  }
  final restored = jsonDecode(rawFence) as Map;
  final oldContext =
      ((restored['remote_scopes'] as List).single as Map)['context'] as Map;
  final context = await store.activeContext();
  final saved = proof?['context'];
  if (context == null ||
      saved is! Map ||
      !contextFields.every((key) => saved[key] == context[key]) ||
      context['dataset_key'] != record.subject['dataset'] ||
      const {
        'contributor_fingerprint',
        'dataset_key',
        'connection_id',
        'consent_grant_id',
        'writer_epoch',
        'source_app',
        'source_mode',
      }.any((key) => context[key] != oldContext[key]) ||
      (record.fields['server'] as Map)['connection'] !=
          reconfirmationDigest('connection', context['connection_id'])) {
    return false;
  }
  final authority = await AuthCommitFence(
    store: store,
    dbUuid: database,
  ).readAuthority();
  auth ??= CommunityAuthService.configuredProvider;
  final login = await auth?.externalAuthSession();
  if (authority?.phase != AuthPhase.stable ||
      authority?.generation != 1 ||
      authority?.row['last_completed_op_id'] != record.confirmationId ||
      login?.usable != true ||
      authority?.ownerId != login?.ownerId ||
      authority?.loginInstance != login?.loginInstance ||
      proof?['login'] != login?.loginInstance ||
      auth == null ||
      !await auth.matchesReconfirmationSession(record)) {
    return false;
  }
  if (!requireCaptureOrigin) return true;
  final origin = await store.meta('sharing_capture_origin_v1');
  final value = jsonDecode(origin ?? 'null');
  return value is Map &&
      value['owner_id'] == login?.ownerId &&
      value['grant_id'] == context['consent_grant_id'] &&
      value['connection_id'] == context['connection_id'] &&
      value['writer_epoch'] == context['writer_epoch'] &&
      value['db_incarnation'] == database;
}
