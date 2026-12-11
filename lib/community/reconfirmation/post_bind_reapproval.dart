import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../../services/app_prefs_keys.dart';
import '../../services/app_version.dart';
import '../../services/runner_legacy_transfer_evidence.dart';
import '../../services/standalone_auth_service.dart';
import '../campaign/control/legacy_adoption.dart';
import '../../services/community_auth_service.dart';
import '../../services/file_storage.dart';
import '../auth/auth_commit_fence.dart';
import '../auth/official_account_change_completion.dart';
import '../auth/same_account_resolution.dart';
import '../campaign/control/control_v2_codec.dart';
import '../campaign/control/legacy_adoption_intake.dart';
import '../campaign/control/legacy_owner_scope.dart';
import '../campaign/control/legacy_producer_inventory.dart'
    show validLegacyOfficialChangeReceipt;
import '../campaign/control/ownership.dart';
import '../client_notice.dart';
import '../upload/sendable_queue.dart';
import '../community_store.dart';
import '../creation_scope_record.dart';
import '../diagnostics/runtime_diagnostics.dart';
import '../gate/access_evidence.dart';
import '../gate/status_verification.dart';
import '../gate/community_account_client.dart';
import '../gate/gate_state.dart';
import '../installation_identity_port.dart';
import '../ownership/admission.dart';
import '../sharing/sharing_status.dart';
import '../update_requirement.dart';
import '../upload/share_upload_service.dart' show ShareUploadScope;
import '../v3/normal_observation.dart';
import '../v3/persistence.dart' show v3StateScope;
import '../v3/source_queue.dart';
import 'reconfirmation_record.dart';

const _denial = 'access_explicit_denial_v1';
const _revision = 'access_denial_revision_v1';
const _origin = 'sharing_capture_origin_v1';
const _changed = AuthFenceWait('reconfirmation_changed');

enum PostBindReapprovalKind {
  kakaoDenial,
  maintenance,
  cloudRecovery,
  officialSave,
}

/// Observes only an already completed D422 installation. It does not validate
/// the old approval as current access.
final class PostBindReapproval {
  PostBindReapproval._({
    required this.record,
    required this.login,
    required this.binding,
    required this.username,
    required this.personal,
    required this.shared,
    required this.attempt,
    required this.configuration,
    required this.authRevision,
    required this.previousDenial,
    required this.previousVerifiedAt,
    required this.kind,
    required this.identityRaw,
    required this.verifiedOldIdentity,
    required this.officialCredentialRevision,
    required this.queueOwner,
    required this.notificationScope,
    required this.credentials,
    required this.prefs,
    required this.auth,
    required this.storageDigest,
    required this.needsOriginWriterAdvance,
    required _ReapprovalSql sql,
  }) : _sql = sql;

  final ReconfirmationRecord record;
  final LegacyOwnerLogin login;
  final ReconfirmationBinding binding;
  final String username, personal, shared, previousDenial, previousVerifiedAt;
  final AccessAttempt attempt;
  final int configuration, authRevision;
  final SharedPreferences prefs;
  final CommunityAuthService auth;
  final String storageDigest;
  final PostBindReapprovalKind kind;
  final String? identityRaw, verifiedOldIdentity, officialCredentialRevision;
  final String queueOwner;
  final String? notificationScope;
  final int credentials;

  /// The sealed origin records an intermediate writer for a newer grant. The
  /// caller must advance it to the live writer before local access passes.
  final bool needsOriginWriterAdvance;
  final _ReapprovalSql _sql;

  bool get isMaintenance => kind != PostBindReapprovalKind.kakaoDenial;
  bool get isCloudRecovery => kind == PostBindReapprovalKind.cloudRecovery;
  bool get isOfficialSave => kind == PostBindReapprovalKind.officialSave;
  String? get progressAttempt =>
      _MaintenanceProgress.parse(_sql.meta[reapprovalProgressKey])?.attempt;
  String? get storedOrigin => _sql.meta[_origin];

  static final _decimal = RegExp(r'^(0|[1-9][0-9]*)$');
  static int? _revisionNumber(Object? value) =>
      value is String && _decimal.hasMatch(value) ? int.tryParse(value) : null;

  static const _originalFields = {
    'contributor_fingerprint',
    'dataset_key',
    'connection_id',
    'consent_grant_id',
    'writer_epoch',
    'source_app',
    'source_mode',
    'policy_version',
    'consent_text_sha256',
  };

  /// Called under the same official-account save guard. The returned write
  /// records success after the phone, username and generation are persisted.
  static Future<Future<void> Function()?> prepareOfficialSaveReceipt(
    CommunityStore store,
    SharedPreferences prefs, {
    required String username,
    required int previous,
  }) async {
    final raw = prefs.getString(processingIdentityKey);
    final proof = AccessEvidence.decode(raw);
    if (proof == null ||
        proof['dataset'] != datasetKeyForOfficialId(username) ||
        proof['native_generation'] is! int ||
        await store.meta(reconfirmationKey) == null) {
      return null;
    }
    final credential = await StandaloneAuthService.manualSaveRevision(
      fromThisProcess: true,
    );
    final installation = await InstallationIdentityPort.inspectExisting();
    final db = await store.meta('db_incarnation');
    if (credential == null ||
        installation is! InstallationIdentityPresent ||
        db == null ||
        proof['database'] != db) {
      return null;
    }
    final receipt = jsonEncode({
      'installation': installation.installId,
      'database': db,
      'dataset': proof['dataset'],
      'previous': previous,
      'next': previous + 1,
      'old_proof': reconfirmationDigest('official_save_proof', raw),
      'credential': reconfirmationDigest(
        'official_save_credential',
        credential,
      ),
    });
    return () => StandaloneAuthService.writeSameAccountSaveReceipt(receipt);
  }

  static Future<PostBindReapproval?> read({
    required CommunityStore store,
    required CommunityAuthService auth,
    required ReconfirmationRecord record,
    required String username,
    required String personal,
    required OwnerLegacyIntakeReader reader,
    bool cloudRecovery = false,
    bool officialSave = false,
  }) async {
    var diagnose = true;
    var group = ReconfirmationStage.maintenanceFiles;
    var outcome = ReconfirmationReason.maintenanceMismatch;
    ReconfirmationAccessMismatch? accessMismatch;
    ReconfirmationQueueReason? queueReason;
    void advance(ReconfirmationStage next) {
      if (diagnose) {
        RuntimeDiagnostics.reconfirmation(
          group,
          ReconfirmationReason.maintenanceMatch,
        );
      }
      group = next;
    }

    try {
      final denial = await store.meta(_denial);
      final maintenance = denial == null;
      diagnose = maintenance;
      if ((cloudRecovery || officialSave) && !maintenance) return null;
      final credentials = StandaloneAuthService.credentialGeneration;
      if (!await record.verify()) return null;
      final shared = await CreationScopeRecord.canonicalizeOwnerDb(store.path);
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
      final transfer = await const MainProcessTransferEvidence().read(shared);
      if (transfer.judgment != LegacyTransferJudgment.notTransferred ||
          transfer.quarantine is! NoQuarantineManifest ||
          await reconfirmationChannel.invokeMethod<String>(
                'readReconfirmationOriginPin',
              ) !=
              record.subject['native_pin']) {
        return null;
      }
      advance(ReconfirmationStage.maintenancePrefs);
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (!await _settingsPermit(
        prefs,
        username,
        store,
        maintenance: maintenance,
      )) {
        return null;
      }
      final configuration = prefs.getInt('native_config_generation') ?? 0;
      final identityRaw = prefs.getString(processingIdentityKey);
      final statusGeneration = await store.meta(statusVerificationKey);
      final officialSession = officialSave
          ? await StandaloneAuthService.readReauthenticationSession(
              username.trim().toLowerCase(),
            )
          : null;
      final credentialRevision = officialSave
          ? await StandaloneAuthService.manualSaveRevision(
              fromThisProcess: false,
            )
          : null;
      if (officialSave && officialSession == null) return null;
      final publishedProof = AccessEvidence.decode(identityRaw);
      if (maintenance &&
          prefs.containsKey(processingIdentityKey) &&
          publishedProof == null) {
        outcome = ReconfirmationReason.maintenanceUnreadable;
        return null;
      }
      final accessRevision =
          prefs.getString(accessRevisionKey) ?? (officialSave ? '0' : null);
      final sqlRevision = await store.meta(_revision);
      // The retained proof records the prefs access stamp and the SQL denial
      // revision separately. An original approval can have prefs stamp zero.
      if (maintenance &&
          (_revisionNumber(accessRevision) == null ||
              (!officialSave && accessRevision != sqlRevision))) {
        return null;
      }
      advance(ReconfirmationStage.maintenanceSecure);
      final authRevision = auth.accountIdentityRevision;
      final session = await auth.readPostBindReapprovalSession(
        checkPending: maintenance,
      );
      if (session == null || (!maintenance && publishedProof == null)) {
        return null;
      }
      final login = session.login;
      final tag = login.tag!;
      final fingerprint = normalContributor(login.owner);
      final dataset = datasetKeyForOfficialId(username);
      final local = record.subject['local_dataset'];
      if (record.subject['dataset'] != dataset ||
          record.subject['target'] !=
              sha256
                  .convert(utf8.encode(username.trim().toLowerCase()))
                  .toString() ||
          record.subject['login'] != _originalLogin(login)) {
        return null;
      }
      advance(ReconfirmationStage.maintenanceObligations);
      if (!await reader.isCompletedReapprovalPersonalScope(
        personal,
        shared,
        login.member,
      )) {
        return null;
      }
      final recordProgress = officialSave
          ? await store.meta(reapprovalProgressKey)
          : null;
      final progress = _OfficialSaveProgress.parse(recordProgress);
      if (recordProgress != null && progress == null) return null;
      final oldIdentity = progress?.oldIdentity ?? identityRaw;
      final proof = AccessEvidence.decode(oldIdentity);
      final past = proof?['context'];
      final pastDenial = _revisionNumber(proof?['reconfirmation_denial']);
      if (!maintenance &&
          (pastDenial == null ||
              _revisionNumber(proof!['access_revision']) == null ||
              proof['reconfirmation_id'] != record.confirmationId ||
              proof['upload_verified'] != true)) {
        return null;
      }

      final sql = await _ReapprovalSql.read(
        store,
        record,
        login.owner,
        maintenance: maintenance,
        cloudRecovery: cloudRecovery,
        officialSave: officialSave,
      );
      final database = sql.meta['db_incarnation'];
      final rev = sql.meta[_revision];
      final next = _revisionNumber(rev);
      if (database == null ||
          next == null ||
          rev != (officialSave ? sqlRevision : accessRevision) ||
          sql.meta[_denial] != (maintenance ? null : 'kakao_required') ||
          sql.meta['revoke_pending'] != null ||
          (maintenance &&
              (sql.meta[sameAccountResolutionKey] != null ||
                  sql.meta[officialAccountChangeCompletionKey] != null)) ||
          sql.meta['local_dataset_id'] != local ||
          sql.meta['work_generation'] != record.subject['work_generation'] ||
          sql.meta['source_generation'] !=
              record.subject['source_generation'] ||
          sql.meta[reconfirmationKey] != record.encoded) {
        return null;
      }

      final memberKey = sha256
          .convert(utf8.encode(jsonEncode(login.member)))
          .toString();
      final control = sql.meta[ownershipUploadKey(database, login.owner)];
      if (control != null &&
          AccountUploadControl.parse(jsonDecode(control)).blocked) {
        return null;
      }
      advance(ReconfirmationStage.maintenanceNative);
      final phase = await ReconfirmationProgress.read(
        record,
        shared,
        scopeRoot: store.creationScopeRoot,
      );
      if (!phase.activated ||
          phase.database != database ||
          sql.meta['creation_receipt'] == null) {
        return null;
      }
      phase.checkCreationSql({
        'creation_receipt': sql.meta['creation_receipt']!,
        'db_incarnation': database,
      });
      final native = await OwnershipBroker.engine.controlTransport().status();
      if (native['code'] != 'Ready' || native['boundDbUuid'] != database) {
        return null;
      }
      final authority = sql.authority;
      if (authority?.phase != AuthPhase.stable ||
          authority?.generation != 1 ||
          authority?.ownerId != login.owner ||
          authority?.loginInstance != tag ||
          authority?.row['last_completed_op_id'] != record.confirmationId ||
          authority?.row['last_completed_descriptor'] !=
              AuthTransitionTarget.login(login.owner, tag).descriptor) {
        return null;
      }

      advance(ReconfirmationStage.maintenanceBinding);
      final fence = sql.meta[reconfirmationFenceKey];
      final receiptKey = _ReapprovalSql.receiptKey(record);
      final receipt = sql.meta[receiptKey];
      if (fence == null ||
          receipt == null ||
          !record.matchesOriginal(fence, receiptKey, receipt)) {
        return null;
      }
      final fenceRow = jsonDecode(fence) as Map;
      final receiptRow = jsonDecode(receipt) as Map;
      final remote = (fenceRow['remote_scopes'] as List).single as Map;
      final effects = (receiptRow['effects'] as List).single as Map;
      final stored = {
        ...effects['after'] as Map,
        'inactive_reason': reconfirmationInactiveReason(record.denialReason),
      };
      final oldContext = remote['context'] as Map;
      final source = maintenance ? sql.context : past;
      if (maintenance &&
          (!validLegacyOfficialChangeReceipt(receiptKey, receipt) ||
              fenceRow['remote_disposition'] != 'pending' ||
              fenceRow['change_id'] != record.original['change_id'] ||
              fenceRow['target_digest'] != record.subject['target'] ||
              receiptRow['generation'] !=
                  (sql.meta['work_generation'] ?? '0') ||
              effects['effect'] != 'deactivated' ||
              effects['before_dataset'] != local ||
              effects['after_dataset'] != local ||
              controlV2Canonical(effects['before']) !=
                  controlV2Canonical(oldContext))) {
        return null;
      }
      if (remote['owner'] != login.owner ||
          remote['namespace'] != login.project ||
          reconfirmationDigest('scope', [remote, stored]) !=
              record.original['scope'] ||
          source is! Map ||
          source['contributor_fingerprint'] !=
              oldContext['contributor_fingerprint'] ||
          source['contributor_fingerprint'] != fingerprint ||
          source['dataset_key'] != oldContext['dataset_key'] ||
          source['dataset_key'] != dataset ||
          source['source_app'] != 'safetyreport-mobile' ||
          source['source_mode'] != 'standalone') {
        return null;
      }
      final connection = source['connection_id'];
      final epoch = source['writer_epoch'];
      final originalWriter = connection == oldContext['connection_id'];
      if (originalWriter
          ? _originalFields.any((key) => source[key] != oldContext[key])
          : connection is! String ||
                !reconfirmationUuid.hasMatch(connection) ||
                epoch is! int ||
                epoch < 1 ||
                const [
                  'consent_grant_id',
                  'policy_version',
                  'consent_text_sha256',
                ].any(
                  (key) =>
                      source[key] is! String ||
                      (source[key] as String).trim().isEmpty,
                )) {
        return null;
      }
      final binding = (
        owner: login.owner,
        dataset: dataset,
        connection: source['connection_id'] as String,
        grant: source['consent_grant_id'] as String,
        epoch: source['writer_epoch'] as int,
        sourceApp: source['source_app'] as String,
        sourceMode: source['source_mode'] as String,
        policy: source['policy_version'] as String,
        policyHash: source['consent_text_sha256'] as String,
      );
      if ((record.fields['server'] as Map)['connection'] !=
              reconfirmationDigest('connection', oldContext['connection_id']) ||
          session.connectionId != binding.connection ||
          session.dataset != dataset ||
          session.epoch != binding.epoch ||
          session.project != login.project) {
        return null;
      }
      if (maintenance && session.consentGrant != binding.grant) return null;
      advance(ReconfirmationStage.maintenanceOrigin);

      final origin = LocalCaptureOrigin.tryParse(
        jsonDecode(sql.meta[_origin] ?? 'null'),
      );
      // A phone that sealed the first D422 grant can later move to a newer
      // grant and a newer writer. Its capture origin then records an
      // intermediate writer that is neither the original D422 connection nor
      // the live one. Accept only that exact monotonic chain.
      final originAdvancedGrantPriorWriter =
          maintenance &&
          !originalWriter &&
          origin != null &&
          origin.isKnownGrant &&
          origin.ownerId == login.owner &&
          origin.dbIncarnation == database &&
          origin.localDatasetId == local &&
          origin.contributorFingerprint == fingerprint &&
          origin.datasetKey == dataset &&
          origin.consentGrantId == binding.grant &&
          origin.consentGrantId != oldContext['consent_grant_id'] &&
          origin.connectionId is String &&
          reconfirmationUuid.hasMatch(origin.connectionId!) &&
          origin.connectionId != oldContext['connection_id'] &&
          origin.connectionId != binding.connection &&
          origin.writerEpoch is int &&
          oldContext['writer_epoch'] is int &&
          origin.writerEpoch! > (oldContext['writer_epoch'] as int) &&
          origin.writerEpoch! < binding.epoch;
      if (origin?.isKnownGrant != true ||
          origin?.ownerId != login.owner ||
          origin?.dbIncarnation != database ||
          origin?.localDatasetId != local ||
          origin?.contributorFingerprint != fingerprint ||
          origin?.datasetKey != dataset ||
          origin?.consentGrantId != binding.grant ||
          !((origin?.connectionId == binding.connection &&
                  origin?.writerEpoch == binding.epoch) ||
              (!originalWriter &&
                  origin?.connectionId == oldContext['connection_id'] &&
                  origin?.writerEpoch == oldContext['writer_epoch']) ||
              originAdvancedGrantPriorWriter)) {
        return null;
      }
      final ctx = sql.context;
      final active = ctx['state'] == 'active' && ctx['inactive_reason'] == null;
      final inactive =
          ctx['state'] == 'inactive' &&
          ctx['inactive_reason'] == 'gate:kakao_required';
      final recoveringCloud =
          cloudRecovery &&
          ctx['state'] == 'inactive' &&
          ctx['inactive_reason'] == 'cloud_unavailable';

      if (officialSave &&
          (!active ||
              proof?['native_generation'] is! int ||
              proof?['upload_verified'] != true)) {
        return null;
      }
      final oldConfiguration = officialSave
          ? proof!['native_generation'] as int
          : configuration;
      if (officialSave) {
        final savedReceipt = AccessEvidence.decode(
          await StandaloneAuthService.readSameAccountSaveReceipt(),
        );
        final recorded = savedReceipt?['next'] == configuration;
        if (oldConfiguration < 0 ||
            oldConfiguration >= configuration ||
            (!recorded && configuration != oldConfiguration + 1) ||
            (recorded &&
                (savedReceipt?['installation'] != install.installId ||
                    savedReceipt?['database'] != database ||
                    savedReceipt?['dataset'] != dataset ||
                    savedReceipt?['previous'] != configuration - 1 ||
                    savedReceipt?['old_proof'] !=
                        reconfirmationDigest(
                          'official_save_proof',
                          oldIdentity,
                        ) ||
                    credentialRevision == null ||
                    savedReceipt?['credential'] !=
                        reconfirmationDigest(
                          'official_save_credential',
                          credentialRevision,
                        )))) {
          return null;
        }
        if (recordProgress != sql.meta[reapprovalProgressKey] ||
            (progress != null &&
                (progress.scope !=
                        _OfficialSaveProgress.scopeFor(
                          record,
                          sql,
                          session.storageDigest,
                          configuration,
                          credentialRevision,
                        ) ||
                    statusGeneration != progress.pending ||
                    (identityRaw != oldIdentity &&
                        (publishedProof?['official_save_id'] != progress.id ||
                            publishedProof?['native_generation'] !=
                                configuration ||
                            publishedProof?['reconfirmation_id'] !=
                                record.confirmationId ||
                            publishedProof?['reconfirmation_denial'] != rev ||
                            publishedProof?['upload_verified'] != true ||
                            publishedProof?['queue_owner'] !=
                                proof?['queue_owner'] ||
                            controlV2Canonical(publishedProof?['context']) !=
                                controlV2Canonical(ctx)))))) {
          return null;
        }
        if (originalWriter &&
            (proof?['reconfirmation_id'] != record.confirmationId ||
                proof?['reconfirmation_denial'] != rev)) {
          return null;
        }
      }

      final at = ctx['verified_at'];
      final accessBinding = AccessBinding(
        namespace: login.project,
        owner: fingerprint,
        memberKey: memberKey,
        dataset: dataset,
        local: local as String,
        database: database,
        login: tag,
        configuration: oldConfiguration,
        context: ctx,
      );
      if (proof != null &&
          (proof['version'] != 1 ||
              proof['owner'] != fingerprint ||
              proof['namespace'] != login.project ||
              proof['dataset'] != dataset ||
              proof['local'] != local ||
              proof['login'] != tag ||
              proof['database'] != database ||
              proof['native_generation'] != oldConfiguration ||
              proof['member_key'] != memberKey ||
              proof['identity'] != accessBinding.identity ||
              !_matchesQueue(proof['queue_owner'], fingerprint) ||
              _revisionNumber(proof['access_revision']) == null ||
              proof['last_success_at'] is! int ||
              (proof['last_success_at'] as int) < 0 ||
              past is! Map ||
              past['state'] != 'active' ||
              past['inactive_reason'] != null ||
              !reconfirmationUtc(past['verified_at']))) {
        return null;
      }
      if ((!active && !inactive && !recoveringCloud) ||
          !reconfirmationUtc(at) ||
          controlV2Canonical({
                ...ctx,
                'state': 'active',
                'inactive_reason': null,
                'verified_at': past is Map ? past['verified_at'] : at,
              }) !=
              controlV2Canonical(past ?? ctx)) {
        return null;
      }
      advance(ReconfirmationStage.maintenanceAccess);
      final rawProgress = sql.meta[reapprovalProgressKey];
      final queueOwner =
          proof?['queue_owner'] as String? ??
          (maintenance
              ? _unclaimedQueueScope(prefs, accessBinding)
              : fingerprint);
      if (queueOwner == null) {
        accessMismatch = ReconfirmationAccessMismatch.queueScope;
        return null;
      }
      if (maintenance) {
        if (!active && !recoveringCloud) {
          accessMismatch = ReconfirmationAccessMismatch.connectionInactive;
          return null;
        }
        if (!sql.queueMatches) {
          accessMismatch = ReconfirmationAccessMismatch.outboxScope;
          queueReason = sql.queueReason;
          return null;
        }
        if (!_cacheAllows(prefs, fingerprint, cloudRecovery: cloudRecovery)) {
          accessMismatch = ReconfirmationAccessMismatch.stateCache;
          return null;
        }
        if (proof != null &&
            (proof['access_revision'] != accessRevision ||
                proof['upload_verified'] is! bool ||
                (proof.containsKey('reconfirmation_id') &&
                    proof['reconfirmation_id'] != record.confirmationId) ||
                (proof.containsKey('reconfirmation_denial') &&
                    proof['reconfirmation_denial'] != rev))) {
          accessMismatch = ReconfirmationAccessMismatch.accessProof;
          return null;
        }
        if (cloudRecovery) {
          final capture = AccessEvidence.decode(sql.meta['offline_capture']);
          final originalContext = {
            ...ctx,
            'state': 'active',
            'inactive_reason': null,
          };
          if (!recoveringCloud) {
            accessMismatch = ReconfirmationAccessMismatch.connectionInactive;
            return null;
          }
          if (rawProgress != null) {
            accessMismatch = ReconfirmationAccessMismatch.progressRecord;
            return null;
          }
          if (proof?['reconfirmation_id'] != record.confirmationId ||
              proof?['reconfirmation_denial'] != rev ||
              proof?['upload_verified'] != true ||
              !reconfirmationKeys(capture, {
                'account',
                'dataset_key',
                'local_dataset_id',
                'context',
                'blocked_reason',
              }) ||
              capture?['blocked_reason'] != null ||
              capture?['account'] != fingerprint ||
              capture?['dataset_key'] != dataset ||
              capture?['local_dataset_id'] != local ||
              controlV2Canonical(capture?['context']) !=
                  controlV2Canonical(originalContext)) {
            accessMismatch = ReconfirmationAccessMismatch.accessProof;
            return null;
          }
        } else if (!officialSave) {
          final progress = _MaintenanceProgress.parse(rawProgress);
          if (rawProgress != null &&
              (progress == null ||
                  !progress.matches(
                    record: record,
                    sql: sql,
                    session: login,
                    storageDigest: session.storageDigest,
                    configuration: configuration,
                    identityRaw: identityRaw,
                    proof: proof,
                    queueOwner: queueOwner,
                  ))) {
            accessMismatch = ReconfirmationAccessMismatch.progressRecord;
            return null;
          }
          final valid =
              progress == null &&
              !originAdvancedGrantPriorWriter &&
              proof?['reconfirmation_id'] == record.confirmationId &&
              proof?['reconfirmation_denial'] == rev &&
              proof?['upload_verified'] == true;
          RuntimeDiagnostics.reconfirmation(
            ReconfirmationStage.maintenanceCurrentAccess,
            valid
                ? ReconfirmationReason.maintenanceMatch
                : ReconfirmationReason.maintenanceMismatch,
          );
          if (valid) {
            outcome = ReconfirmationReason.maintenanceMatch;
            return null;
          }
        }
      } else {
        final progress = PostBindReapprovalProgress.parse(rawProgress);
        if (rawProgress != null && progress == null) {
          return null;
        }
        if (progress != null &&
            !progress.matches(record, database, tag, binding)) {
          return null;
        }
        final eligibleTimeline = progress == null
            ? !active &&
                  next > pastDenial! &&
                  at == (past as Map)['verified_at']
            : progress.permits(
                active: active,
                revision: next,
                verifiedAt: at as String,
                proofDenial: pastDenial!,
                proofRevision: proof!['access_revision'] as String,
                proofVerifiedAt: (past as Map)['verified_at'] as String,
              );
        if (!eligibleTimeline) return null;
      }

      outcome = ReconfirmationReason.maintenanceMatch;
      return PostBindReapproval._(
        record: record,
        login: login,
        binding: binding,
        username: username,
        personal: personal,
        shared: shared,
        attempt: AccessAttempt(
          rev!,
          sql.meta['work_generation'] ?? '0',
          local,
          database,
          accessRevision!,
          statusGeneration: statusGeneration,
          identityAtStart: identityRaw,
          configuration: configuration,
          username: username,
        ),
        configuration: configuration,
        authRevision: authRevision,
        previousDenial: '$pastDenial',
        previousVerifiedAt: (past is Map ? past['verified_at'] : at) as String,
        kind: officialSave
            ? PostBindReapprovalKind.officialSave
            : cloudRecovery
            ? PostBindReapprovalKind.cloudRecovery
            : maintenance
            ? PostBindReapprovalKind.maintenance
            : PostBindReapprovalKind.kakaoDenial,
        identityRaw: identityRaw,
        verifiedOldIdentity: oldIdentity,
        officialCredentialRevision: credentialRevision,
        queueOwner: queueOwner,
        notificationScope: maintenance
            ? prefs.getString('user_action.items_scope')
            : null,
        credentials: credentials,
        prefs: prefs,
        auth: auth,
        storageDigest: session.storageDigest,
        needsOriginWriterAdvance: originAdvancedGrantPriorWriter,
        sql: sql,
      );
    } on FormatException {
      outcome = ReconfirmationReason.maintenanceUnreadable;
      return null;
    } on TypeError {
      outcome = ReconfirmationReason.maintenanceUnreadable;
      return null;
    } on StateError {
      outcome = ReconfirmationReason.maintenanceUnreadable;
      return null;
    } on AuthFenceWait {
      if (!diagnose) rethrow;
      return null;
    } on Exception {
      if (!diagnose) rethrow;
      outcome = ReconfirmationReason.maintenanceUnreadable;
      return null;
    } finally {
      if (diagnose) {
        RuntimeDiagnostics.reconfirmation(
          group,
          outcome,
          accessMismatch: accessMismatch,
          queueReason: queueReason,
        );
      }
    }
  }

  static String? _unclaimedQueueScope(
    SharedPreferences prefs,
    AccessBinding binding,
  ) {
    final items = prefs.getString('user_action.items_scope');
    final scoped = '${binding.owner}:${binding.identity}';
    if (items == null || items.isEmpty || items == scoped) return scoped;
    return items == binding.owner ? binding.owner : null;
  }

  static bool _cacheAllows(
    SharedPreferences prefs,
    String owner, {
    bool cloudRecovery = false,
  }) {
    final raw = prefs.getString('community_gate_cache_v1');
    if (raw == null) return true;
    final cache = AccessEvidence.decode(raw);
    final state = cache?['state'];
    return (state == 'ok' ||
            state == 'verification_required' ||
            (cloudRecovery && state == 'cloud_unavailable')) &&
        (cache?['owner'] == null || cache?['owner'] == owner);
  }

  static bool _matchesQueue(Object? queue, String owner) =>
      queue == owner ||
      queue is String &&
          queue.startsWith('$owner:') &&
          reconfirmationHash.hasMatch(queue.substring(owner.length + 1));

  static String _originalLogin(LegacyOwnerLogin login) =>
      reconfirmationDigest('login', [
        login.owner,
        login.member,
        login.connectedAt,
        null,
        login.project,
        login.sessionId,
      ]);

  bool permits(LegacyOwnerLogin session, ReconfirmationBinding expected) =>
      identical(session, login) &&
      expected == binding &&
      session.tag != null &&
      session.sessionId != null &&
      record.subject['login'] == _originalLogin(session);

  static Future<bool> _settingsPermit(
    SharedPreferences prefs,
    String username,
    CommunityStore store, {
    required bool maintenance,
  }) async =>
      username.trim().isNotEmpty &&
      prefs.getString(AppPrefsKeys.appMode) == 'standalone' &&
      prefs.getString(AppPrefsKeys.standaloneUsername) == username &&
      prefs.getBool(AppPrefsKeys.standaloneDemoMode) != true &&
      prefs.getBool(AppPrefsKeys.communityOwnerQuarantined) != true &&
      prefs.getBool('user_action.writer_superseded') != true &&
      (maintenance
          ? _unlockedSettings(prefs)
          : !(await UpdateRequirement.load(prefs)).locked) &&
      !await _lockedNotice(store);

  static bool _unlockedSettings(SharedPreferences prefs) {
    final consentLock = prefs.get('community_server_consent_lock');
    final accountLock = prefs.get('community_client_account_lock_v1');
    if ((consentLock != null && consentLock != 0) ||
        (accountLock != null && accountLock != 0)) {
      return false;
    }
    final raw = prefs.get(UpdateRequirement.prefsKey);
    if (raw == null) return true;
    final value = raw is String ? jsonDecode(raw) : null;
    if (value is! Map || value['locked'] is! bool) return false;
    if (value['locked'] == false) return true;
    return (compareAppVersions(AppVersion.value, value['min_version']) ?? -1) >=
        0;
  }

  static Future<bool> _lockedNotice(CommunityStore store) async {
    final raw = await store.meta('client_notice');
    if (raw == null) return false;
    final notice = jsonDecode(raw);
    return notice is! Map<String, Object?> ||
        !ClientNotice.valid(notice) ||
        (notice['level'] == 'required' &&
            ClientNotice.applies(notice, AppVersion.value));
  }

  bool sameAttempt(PostBindReapproval other) =>
      identical(auth, other.auth) &&
      authRevision == other.authRevision &&
      username == other.username &&
      personal == other.personal &&
      shared == other.shared &&
      configuration == other.configuration &&
      controlV2Canonical(login.identity) ==
          controlV2Canonical(other.login.identity) &&
      login.sessionId == other.login.sessionId &&
      (isCloudRecovery
          ? statusVerificationMatches(
              attempt.statusGeneration,
              other.attempt.statusGeneration,
            )
          : attempt.statusGeneration == other.attempt.statusGeneration) &&
      storageDigest == other.storageDigest &&
      verifiedOldIdentity == other.verifiedOldIdentity &&
      officialCredentialRevision == other.officialCredentialRevision &&
      kind == other.kind &&
      (!isMaintenance ||
          (identityRaw == other.identityRaw &&
              credentials == other.credentials &&
              notificationScope == other.notificationScope)) &&
      previousDenial == other.previousDenial &&
      previousVerifiedAt == other.previousVerifiedAt &&
      _sql.stamp == other._sql.stamp;

  Future<bool> currentPrefs() async {
    await prefs.reload();
    return (!isOfficialSave ||
            (await StandaloneAuthService.readReauthenticationSession(
                      username.trim().toLowerCase(),
                    ) !=
                    null &&
                await StandaloneAuthService.manualSaveRevision(
                      fromThisProcess: false,
                    ) ==
                    officialCredentialRevision)) &&
        auth.accountIdentityRevision == authRevision &&
        (!isMaintenance ||
            (StandaloneAuthService.credentialGeneration == credentials &&
                prefs.getBool(AppPrefsKeys.communityOwnerQuarantined) != true &&
                prefs.getString('user_action.items_scope') ==
                    notificationScope &&
                _cacheAllows(
                  prefs,
                  normalContributor(login.owner),
                  cloudRecovery: isCloudRecovery,
                ) &&
                _unlockedSettings(prefs))) &&
        (prefs.getString(accessRevisionKey) ?? (isOfficialSave ? '0' : null)) ==
            attempt.nativeRevision &&
        (prefs.getInt('native_config_generation') ?? 0) == configuration &&
        prefs.getString(AppPrefsKeys.standaloneUsername) == username &&
        prefs.getString(AppPrefsKeys.appMode) == 'standalone' &&
        prefs.getBool(AppPrefsKeys.standaloneDemoMode) != true &&
        prefs.getBool('user_action.writer_superseded') != true;
  }

  Future<void> checkSql(CommunityStore store, Transaction tx) =>
      _checkSql(store, tx, _sql);

  Future<void> _checkSql(
    CommunityStore store,
    Transaction tx,
    _ReapprovalSql expected,
  ) async {
    if ((await _ReapprovalSql.read(
          store,
          record,
          login.owner,
          transaction: tx,
          maintenance: isMaintenance,
          cloudRecovery: isCloudRecovery,
          officialSave: isOfficialSave,
        )).stamp !=
        expected.stamp) {
      throw _changed;
    }
  }

  Future<bool> maintenanceFilesCurrent(OwnerLegacyIntakeReader reader) async {
    final install = await InstallationIdentityPort.inspectExisting();
    final transfer = await const MainProcessTransferEvidence().read(shared);
    final native = await OwnershipBroker.engine.controlTransport().status();
    return install is InstallationIdentityPresent &&
        transfer.judgment == LegacyTransferJudgment.notTransferred &&
        transfer.quarantine is NoQuarantineManifest &&
        native['code'] == 'Ready' &&
        native['boundDbUuid'] == attempt.database &&
        await reconfirmationChannel.invokeMethod<String>(
              'readReconfirmationOriginPin',
            ) ==
            record.subject['native_pin'] &&
        record.matchesFiles(
          installation: install.installId,
          filesDigest: reconfirmationFilesDigest(
            install.installId,
            personal,
            await DatabaseFiles.identity(File(personal)),
            shared,
            await DatabaseFiles.identity(File(shared)),
          ),
        ) &&
        await reader.isCompletedReapprovalPersonalScope(
          personal,
          shared,
          login.member,
        );
  }

  Future<({AccessAttempt attempt, String marker, String id})?> holdOfficialSave(
    CommunityStore store,
    AccessEvidence evidence, {
    required bool Function() live,
  }) async {
    if (!isOfficialSave) throw _changed;
    final prior = _sql.meta[reapprovalProgressKey];
    final id = _OfficialSaveProgress.parse(prior)?.id ?? newUuidV4();
    late String marker;
    final held = await evidence.markStatusUnknown(
      attempt,
      stillCurrent: live,
      expectedProgress: prior,
      writeProgress: (tx, generation) async {
        await checkSql(store, tx);
        if (!live() ||
            !await currentPrefs() ||
            prefs.getString(processingIdentityKey) != identityRaw) {
          throw _changed;
        }
        marker = jsonEncode({
          'purpose': 'same_official_save',
          'id': id,
          'old_proof': verifiedOldIdentity,
          'pending': generation,
          'scope': _OfficialSaveProgress.scopeFor(
            record,
            _sql,
            storageDigest,
            configuration,
            officialCredentialRevision,
          ),
        });
        await store.setMeta(reapprovalProgressKey, marker, tx);
      },
    );
    return held == null ? null : (attempt: held, marker: marker, id: id);
  }

  Future<void> checkOfficialSaveMarker(
    CommunityStore store,
    Transaction tx,
    String marker,
  ) async {
    final actual = await _ReapprovalSql.read(
      store,
      record,
      login.owner,
      transaction: tx,
      maintenance: true,
      officialSave: true,
    );
    if (actual.stampWithoutProgress != _sql.stampWithoutProgress ||
        actual.meta[reapprovalProgressKey] != marker) {
      throw _changed;
    }
  }

  Future<String> beginMaintenance(
    CommunityStore store, {
    required String attemptId,
    required DateTime successfulAt,
    required Future<bool> Function() current,
  }) async {
    final marker = _MaintenanceProgress.encode(
      attempt: progressAttempt ?? attemptId,
      scope: _MaintenanceProgress.scope(
        record,
        _sql,
        login,
        storageDigest,
        configuration,
      ),
      proof: identityRaw,
      queue: queueOwner,
      successfulAt: successfulAt,
    );
    await store.transaction((tx) async {
      await checkSql(store, tx);
      if (!await current() ||
          prefs.getString(processingIdentityKey) != identityRaw) {
        throw _changed;
      }
      await store.setMeta(reapprovalProgressKey, marker, tx);
    });
    return marker;
  }

  Future<void> checkMaintenanceMarker(
    CommunityStore store,
    Transaction tx,
    String? marker,
  ) async {
    final actual = await _ReapprovalSql.read(
      store,
      record,
      login.owner,
      transaction: tx,
      maintenance: true,
    );
    if (actual.stampWithoutProgress != _sql.stampWithoutProgress ||
        actual.meta[reapprovalProgressKey] != marker) {
      throw _changed;
    }
  }

  Future<void> writeProgress(
    CommunityStore store,
    Transaction tx,
    String attemptId,
  ) async {
    final active = (await store.context(tx))!;
    if (active['state'] != 'active' ||
        active['inactive_reason'] != null ||
        _originalFields.any((key) => active[key] != _sql.context[key]) ||
        !reconfirmationUtc(active['verified_at'])) {
      throw _changed;
    }
    await store.setMeta(
      reapprovalProgressKey,
      jsonEncode({
        'v': 1,
        'purpose': reapprovalProgressKey,
        'approval_digest': sha256
            .convert(utf8.encode(record.encoded))
            .toString(),
        'confirmation_id': record.confirmationId,
        'attempt_id': attemptId,
        'db_incarnation': attempt.database,
        'login_instance': login.tag,
        'connection_id': binding.connection,
        'writer_epoch': binding.epoch,
        'denial_revision': attempt.denial,
        'access_revision': attempt.nativeRevision,
        'previous_denial_revision': previousDenial,
        'previous_verified_at': previousVerifiedAt,
        'activated_verified_at': active['verified_at'],
      }),
      tx,
    );
  }

  Future<Future<void> Function(Transaction)> guardActivation(
    CommunityStore store,
    String attemptId,
  ) async {
    final active = await _ReapprovalSql.read(store, record, login.owner);
    final progress = PostBindReapprovalProgress.parse(
      active.meta[reapprovalProgressKey],
    );
    if (progress?.fields['attempt_id'] != attemptId ||
        active.context['verified_at'] !=
            progress?.fields['activated_verified_at'] ||
        active.context['state'] != 'active' ||
        active.context['inactive_reason'] != null ||
        _originalFields.any(
          (key) => active.context[key] != _sql.context[key],
        ) ||
        controlV2Canonical(active.authority?.row) !=
            controlV2Canonical(_sql.authority?.row) ||
        _sql.meta.entries.any(
          (entry) =>
              entry.key != reapprovalProgressKey &&
              active.meta[entry.key] != entry.value,
        )) {
      throw _changed;
    }
    return (tx) => _checkSql(store, tx, active);
  }

  /// Test-only entry to the queue verdict. Production reads run inside
  /// [_ReapprovalSql.read]'s transaction; this wrapper keeps that shape.
  @visibleForTesting
  static Future<(bool, ReconfirmationQueueReason?)> pendingQueueVerdictForTest({
    required CommunityStore store,
    required String? local,
    required String owner,
    required Map<String, Object?> context,
    required String rawFence,
  }) async {
    final verdict = await store.transaction(
      (tx) =>
          _ReapprovalSql._samePendingQueue(tx, local, owner, context, rawFence),
    );
    return (verdict.matches, verdict.reason);
  }
}

final class _ReapprovalSql {
  _ReapprovalSql(
    this.meta,
    this.context,
    this.authority,
    this.receipts,
    this.queueMatches,
    this.queueReason,
  );
  final Map<String, String?> meta;
  final Map<String, Object?> context;
  final AuthAuthoritySnapshot? authority;
  final List<String> receipts;
  final bool queueMatches;
  final ReconfirmationQueueReason? queueReason;

  String get stamp => controlV2Canonical([
    meta,
    context,
    authority?.row,
    receipts,
    queueMatches,
  ]);
  String get stampWithoutProgress => controlV2Canonical([
    {...meta}..remove(reapprovalProgressKey),
    context,
    authority?.row,
    receipts,
    queueMatches,
  ]);
  static String receiptKey(ReconfirmationRecord record) =>
      '$reconfirmationReceiptPrefix${record.original['operation_id']}';

  static Future<_ReapprovalSql> read(
    CommunityStore store,
    ReconfirmationRecord record,
    String owner, {
    Transaction? transaction,
    bool maintenance = false,
    bool cloudRecovery = false,
    bool officialSave = false,
  }) async {
    Future<_ReapprovalSql> read(Transaction tx) async {
      final key = receiptKey(record);
      final db = await store.meta('db_incarnation', tx);
      final meta = {
        'db_incarnation': db,
        for (final key in [
          _denial,
          _revision,
          _origin,
          reconfirmationFenceKey,
          reconfirmationKey,
          reapprovalProgressKey,
          'creation_receipt',
          'local_dataset_id',
          'work_generation',
          'source_generation',
          'revoke_pending',
          key,
          'client_notice',
          if (cloudRecovery) 'offline_capture',
          if (maintenance) ...[
            sameAccountResolutionKey,
            officialAccountChangeCompletionKey,
          ],
          if (db != null) ownershipUploadKey(db, owner),
        ])
          key: await store.meta(key, tx),
      };
      final receipts = [
        for (final row in await tx.query(
          'meta',
          columns: ['key'],
          where: 'key GLOB ?',
          whereArgs: ['$reconfirmationReceiptPrefix*'],
        ))
          row['key'] as String,
      ];
      if (receipts.length != 1 ||
          receipts.single != key ||
          (await tx.query(
            'meta',
            columns: ['key'],
            where: 'key GLOB ?',
            whereArgs: ['deletion_pending:*'],
            limit: 1,
          )).isNotEmpty) {
        throw _changed;
      }
      final originals = await tx.rawQuery(
        'SELECT key, CAST(value AS BLOB) AS raw FROM meta WHERE key IN (?, ?, ?)',
        [reconfirmationKey, reconfirmationFenceKey, key],
      );
      final digests = {
        reconfirmationKey: sha256
            .convert(utf8.encode(record.encoded))
            .toString(),
        reconfirmationFenceKey: record.original['fence'],
        key: record.original['receipt'],
      };
      if (originals.length != digests.length ||
          originals.any((row) {
            final raw = row['raw'];
            return raw is! List<int> ||
                sha256.convert(raw).toString() != digests[row['key']];
          })) {
        throw _changed;
      }
      final authority = db == null
          ? null
          : await AuthCommitFence(store: store, dbUuid: db).readAuthority(tx);
      final context = await store.context(tx) ?? const <String, Object?>{};
      final queue = !maintenance
          ? _QueueVerdict.match
          : await _samePendingQueue(
              tx,
              meta['local_dataset_id'],
              owner,
              context,
              meta[reconfirmationFenceKey]!,
            );
      return _ReapprovalSql(
        meta,
        context,
        authority,
        receipts,
        !maintenance ? true : queue.matches,
        queue.reason,
      );
    }

    return transaction == null ? store.transaction(read) : read(transaction);
  }

  /// P1 ∧ P2, shared by plain maintenance, cloud recovery and official save.
  /// The mode no longer changes the verdict (issue 176).
  static Future<_QueueVerdict> _samePendingQueue(
    Transaction tx,
    String? local,
    String owner,
    Map<String, Object?> context,
    String rawFence,
  ) async {
    final fingerprint = normalContributor(owner);
    final epoch = context['writer_epoch'];
    if (local == null ||
        context['contributor_fingerprint'] != fingerprint ||
        context['connection_id'] is! String ||
        epoch is! int ||
        context['dataset_key'] is! String ||
        context['consent_grant_id'] is! String) {
      return const _QueueVerdict.reject(
        ReconfirmationQueueReason.contextInvalid,
      );
    }
    final fence = jsonDecode(rawFence) as Map;
    final remote = (fence['remote_scopes'] as List).single as Map;
    final namespace = remote['namespace'] as String;
    final original = (remote['context'] as Map).cast<String, Object?>();
    final originalEpoch = original['writer_epoch'];
    final connectionChanged =
        original['connection_id'] != context['connection_id'];
    if (remote['owner'] != owner ||
        original['contributor_fingerprint'] != fingerprint ||
        original['dataset_key'] != context['dataset_key'] ||
        original['connection_id'] is! String ||
        originalEpoch is! int ||
        original['consent_grant_id'] is! String ||
        (connectionChanged
            ? originalEpoch >= epoch
            : originalEpoch != epoch ||
                  original['connection_id'] != context['connection_id'] ||
                  original['consent_grant_id'] !=
                      context['consent_grant_id'])) {
      return const _QueueVerdict.reject(
        ReconfirmationQueueReason.contextInvalid,
      );
    }
    // When the connection did not change, the fence original IS the current
    // writer; do not accept a different tuple as its "original".
    final originalTuple = connectionChanged ? original : context;
    final contextArgs = <Object?>[
      namespace,
      fingerprint,
      context['connection_id'],
      context['consent_grant_id'],
    ];
    final sealed = await readSealedScopes(tx);

    // P1: every row the current writer can still select or revive is its own
    // writer tuple. L1 pickable and L2 revivable share the uploader's own
    // scope/state pieces; L3 is the uploader's outbox-less journal reenqueue.
    final sealedSendableArgs = <Object?>[];
    final sealedSendable = sealedJournalExclusion(
      sealed,
      sealedSendableArgs,
      'j',
    );
    final sendable = await tx.rawQuery(
      'SELECT 1 FROM outbox o JOIN source_journal j ON j.event_id=o.event_id '
      "WHERE o.state!='dead_letter' AND ("
      'o.state IN ${legacyUploadStatesIn(legacyUploadLiveStates)} '
      'OR (o.state IN $clientUpgradeRevivableOutboxStatesIn '
      'AND o.last_error_code IS ?)) '
      ' AND $legacyUploadScopePredicate'
      " AND (j.blocked_reason IS NULL OR j.blocked_reason='' "
      'OR j.blocked_reason IS ?) '
      '$sealedSendable '
      'AND (j.writer_epoch IS NOT ? OR j.dataset_key IS NOT ?) LIMIT 1',
      [
        clientUpgradeOutboxErrorCode,
        ...contextArgs,
        clientUpgradeJournalBlockedReason,
        ...sealedSendableArgs,
        context['writer_epoch'],
        context['dataset_key'],
      ],
    );
    if (sendable.isNotEmpty) {
      return const _QueueVerdict.reject(
        ReconfirmationQueueReason.sendableForeign,
      );
    }
    final sealedReenqueueArgs = <Object?>[];
    final sealedReenqueue = sealedJournalExclusion(
      sealed,
      sealedReenqueueArgs,
      'j',
    );
    final reenqueue = await tx.rawQuery(
      '${legacyReenqueueableP1Query(sealedReenqueue)} '
      'AND (j.writer_epoch IS NOT ? OR j.dataset_key IS NOT ?) LIMIT 1',
      [
        receiptGlob,
        clientUpgradeJournalBlockedReason,
        ...contextArgs,
        ...sealedReenqueueArgs,
        context['writer_epoch'],
        context['dataset_key'],
      ],
    );
    if (reenqueue.isNotEmpty) {
      return const _QueueVerdict.reject(
        ReconfirmationQueueReason.sendableForeign,
      );
    }

    // P2: every remaining unsent outbox row is attributed to this install.
    final retired = await _retiredLocals(tx, local);
    const lineage =
        '(j.connection_id IS ? AND j.writer_epoch IS ? AND j.consent_grant_id IS ?) '
        'OR (j.connection_id IS ? AND j.writer_epoch IS ? AND j.consent_grant_id IS ?) '
        'OR (j.connection_id IS NOT NULL AND length(trim(j.connection_id))>0 '
        "AND typeof(j.writer_epoch)='integer' "
        'AND j.writer_epoch>? AND j.writer_epoch<? '
        'AND j.connection_id IS NOT ? AND j.connection_id IS NOT ? '
        'AND (j.consent_grant_id IS ? OR j.consent_grant_id IS ?))';
    final lineageArgs = <Object?>[
      context['connection_id'],
      context['writer_epoch'],
      context['consent_grant_id'],
      originalTuple['connection_id'],
      originalTuple['writer_epoch'],
      originalTuple['consent_grant_id'],
      originalTuple['writer_epoch'],
      context['writer_epoch'],
      context['connection_id'],
      originalTuple['connection_id'],
      context['consent_grant_id'],
      originalTuple['consent_grant_id'],
    ];
    final retiredIn = retired.isEmpty
        ? null
        : '(${List.filled(retired.length, '?').join(',')})';
    final retiredBranch = retiredIn == null
        ? '0'
        : 'j.local_dataset_id IN $retiredIn';
    final attributionWhere = <String>[
      'j.event_id IS NULL',
      '(j.local_dataset_id IS ? AND NOT (j.project_namespace IS ? '
          'AND j.contributor_fingerprint IS ? AND j.dataset_key IS ? '
          'AND ($lineage)))',
      '(j.local_dataset_id IS NOT ? AND NOT ('
          '(j.writer_epoch IS NULL '
          "OR (typeof(j.writer_epoch)='integer' AND j.writer_epoch<=?)) "
          'AND (j.connection_id IS NOT ? OR j.writer_epoch IS ?) '
          'AND j.project_namespace IS ? '
          'AND j.contributor_fingerprint IS ? '
          'AND $retiredBranch))',
    ];
    final attributionArgs = <Object?>[
      local,
      namespace,
      fingerprint,
      context['dataset_key'],
      ...lineageArgs,
      local,
      context['writer_epoch'],
      context['connection_id'],
      context['writer_epoch'],
      namespace,
      fingerprint,
      if (retiredIn != null) ...retired,
    ];
    final attribution = await tx.rawQuery(
      'SELECT j.event_id AS journal_event, '
      'j.local_dataset_id AS local_dataset_id '
      'FROM outbox o LEFT JOIN source_journal j ON j.event_id=o.event_id '
      "WHERE o.state!='dead_letter' AND (${attributionWhere.join(' OR ')}) "
      'LIMIT 1',
      attributionArgs,
    );
    if (attribution.isNotEmpty) {
      final row = attribution.first;
      if (row['journal_event'] == null) {
        return const _QueueVerdict.reject(ReconfirmationQueueReason.orphan);
      }
      final journalLocal = row['local_dataset_id'];
      if (journalLocal != local && !retired.contains(journalLocal)) {
        return const _QueueVerdict.reject(
          ReconfirmationQueueReason.retiredUnknown,
        );
      }
      return const _QueueVerdict.reject(
        ReconfirmationQueueReason.outboxUnattributed,
      );
    }

    final tables = await tx.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_source_queue'",
    );
    if (tables.isEmpty) return _QueueVerdict.match;
    final expected = v3NormalQueueScope(
      namespace: namespace,
      owner: owner,
      local: local,
      context: context,
    );
    final scopes = <String>[expected];
    if (connectionChanged) {
      final originalScope = _retiredQueueScope(
        namespace,
        owner,
        local,
        originalTuple,
      );
      if (originalScope != null && !scopes.contains(originalScope)) {
        scopes.add(originalScope);
      }
    }
    for (final retiredLocal in retired) {
      for (final retiredContext in [
        context,
        if (connectionChanged) originalTuple,
      ]) {
        final scope = _retiredQueueScope(
          namespace,
          owner,
          retiredLocal,
          retiredContext,
        );
        if (scope != null && !scopes.contains(scope)) scopes.add(scope);
      }
    }
    final hasLinks = (await tx.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_client_state'",
    )).isNotEmpty;
    final hasHandoff =
        (await tx.rawQuery(
          "SELECT 1 FROM sqlite_master WHERE type='table' "
          "AND name IN ('legacy_outbox_handoff','legacy_outbox_handoff_items')",
        )).length ==
        2;
    final explanation = <String>[];
    final explanationArgs = <Object?>[];
    // Issue 179: an old dataset_key/local scope is explainable when the app
    // recorded a link or handoff for one of this installation's journal
    // contexts. Enumerate the recorded (local, dataset, grant) rows.
    final contexts = await tx.rawQuery(
      'SELECT DISTINCT local_dataset_id, dataset_key, consent_grant_id '
      'FROM source_journal WHERE project_namespace IS ? '
      'AND contributor_fingerprint IS ? AND local_dataset_id IS NOT NULL '
      'AND dataset_key IS NOT NULL AND consent_grant_id IS NOT NULL '
      'AND (consent_grant_id IS ? OR consent_grant_id IS ?)',
      [
        namespace,
        fingerprint,
        context['consent_grant_id'],
        originalTuple['consent_grant_id'],
      ],
    );
    final seen = <String>{};
    for (final row in contexts) {
      final linkedLocal = row['local_dataset_id'] as String;
      final linkedDataset = row['dataset_key'] as String;
      final linkedGrant = row['consent_grant_id'] as String;
      if (!seen.add('$linkedLocal|$linkedDataset|$linkedGrant')) continue;
      if (linkedLocal == local
          ? linkedDataset != context['dataset_key']
          : !retired.contains(linkedLocal)) {
        continue;
      }
      if (hasLinks) {
        explanation.add(r'''EXISTS (
          SELECT 1 FROM source_journal j
          JOIN v3_client_state s
            ON s.scope=?
            AND s.key='capture_link:' || q.scope || ':' || j.event_id
          WHERE j.project_namespace IS ? AND j.local_dataset_id IS ?
            AND j.contributor_fingerprint IS ? AND j.dataset_key IS ?
            AND j.consent_grant_id IS ?
            AND (j.writer_epoch IS NULL
              OR (typeof(j.writer_epoch)='integer' AND j.writer_epoch<=?))
            AND j.source_report_id IS q.source_id
            AND CASE WHEN json_valid(s.value) THEN
              json_extract(s.value, '$.scope') IS ?
              AND json_extract(s.value, '$.queue_item_id') IS q.item_id
            ELSE 0 END
        )''');
        explanationArgs.addAll([
          v3StateScope(
            owner: owner,
            dataset: linkedDataset,
            local: linkedLocal,
          ),
          namespace,
          linkedLocal,
          fingerprint,
          linkedDataset,
          linkedGrant,
          context['writer_epoch'],
          normalObligationScope(
            ShareUploadScope(
              projectNamespace: namespace,
              ownerId: owner,
              datasetKey: linkedDataset,
              localDatasetId: linkedLocal,
              consentGrantId: linkedGrant,
            ),
          ),
        ]);
      }
    }
    if (hasHandoff) {
      final retiredBranch = retiredIn == null
          ? '0'
          : 'j.local_dataset_id IN $retiredIn AND j.dataset_key IS NOT NULL '
                'AND length(j.dataset_key)>0';
      explanation.add(
        r'''EXISTS (
        SELECT 1 FROM legacy_outbox_handoff_items i
        JOIN legacy_outbox_handoff h ON h.origin=i.origin
        JOIN source_journal j
          ON CASE WHEN json_valid(h.value) THEN
            j.event_id = json_extract(h.value, '$.proof.journal_event_id')
          ELSE 0 END
        WHERE i.item_id=q.item_id
          AND CASE WHEN json_valid(h.value) THEN
            json_extract(h.value, '$.item_id') IS q.item_id
            AND json_extract(h.value, '$.queue_scope') IS q.scope
            AND json_extract(h.value, '$.identity') IS q.identity
            AND json_extract(h.value, '$.proof.owner') IS ?
            AND typeof(json_extract(h.value, '$.proof.writer_epoch'))='integer'
            AND json_extract(h.value, '$.proof.writer_epoch') <= ?
            AND json_extract(h.value, '$.proof.project_namespace') IS ?
            AND json_extract(h.value, '$.proof.contributor_fingerprint') IS ?
            AND json_extract(h.value, '$.proof.source_report_id') IS q.source_id
            AND j.project_namespace IS ?
            AND j.contributor_fingerprint IS ?
            AND j.local_dataset_id IS
              json_extract(h.value, '$.proof.local_dataset_id')
            AND j.dataset_key IS json_extract(h.value, '$.proof.dataset_key')
            AND j.consent_grant_id IS
              json_extract(h.value, '$.proof.consent_grant_id')
            AND j.source_report_id IS q.source_id
            AND (j.consent_grant_id IS ? OR j.consent_grant_id IS ?)
            AND ((j.local_dataset_id IS ? AND j.dataset_key IS ?)
              OR (j.local_dataset_id IS NOT ? AND ''' +
            retiredBranch +
            r'''))
          ELSE 0 END
      )''',
      );
      explanationArgs.addAll([
        owner,
        context['writer_epoch'],
        namespace,
        fingerprint,
        namespace,
        fingerprint,
        context['consent_grant_id'],
        originalTuple['consent_grant_id'],
        local,
        context['dataset_key'],
        local,
        if (retiredIn != null) ...retired,
      ]);
    }
    if (explanation.isEmpty) explanation.add('0');
    final placeholders = List.filled(scopes.length, '?').join(',');
    final unexplained = await tx.rawQuery(
      "SELECT q.scope AS scope, q.item_id AS item_id, "
      "q.identity AS identity, q.source_id AS source_id "
      "FROM v3_source_queue q WHERE q.delivery='pending' "
      'AND q.scope NOT IN ($placeholders) '
      'AND NOT (${explanation.join(' OR ')})',
      [...scopes, ...explanationArgs],
    );
    if (unexplained.isEmpty) return _QueueVerdict.match;
    final reuploadRows = await tx.query(
      'meta',
      columns: ['key', 'value'],
      where: 'key LIKE ?',
      whereArgs: ['$v3ReuploadSourcePrefix%'],
    );
    final reupload = <String, String>{
      for (final row in reuploadRows)
        row['key'] as String: row['value'] as String,
    };
    for (final row in unexplained) {
      final key = v3ReuploadSourceKey(
        row['scope'] as String,
        row['item_id'] as String,
      );
      if (!_reuploadExplains(
        row,
        reupload[key],
        namespace: namespace,
        owner: owner,
        fingerprint: fingerprint,
        currentGrant: context['consent_grant_id'] as String,
        originalGrant: originalTuple['consent_grant_id'] as String,
        currentLocal: local,
        currentDataset: context['dataset_key'] as String,
        retired: retired,
        currentEpoch: context['writer_epoch'] as int,
      )) {
        return const _QueueVerdict.reject(
          ReconfirmationQueueReason.v3Unexplained,
        );
      }
    }
    return _QueueVerdict.match;
  }

  static bool _reuploadExplains(
    Map<String, Object?> item,
    String? raw, {
    required String namespace,
    required String owner,
    required String fingerprint,
    required String currentGrant,
    required String originalGrant,
    required String currentLocal,
    required String currentDataset,
    required Set<String> retired,
    required int currentEpoch,
  }) {
    if (raw == null) return false;
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return false;
    }
    if (decoded is! Map) return false;
    if (decoded['source_id'] != item['source_id']) return false;
    final identity = item['identity'];
    final initial = decoded['initial_identity'];
    final resolved = decoded['resolved_identity'];
    if (identity != initial && !(resolved is String && identity == resolved)) {
      return false;
    }
    if (decoded['project_namespace'] != namespace ||
        decoded['owner'] != owner ||
        decoded['contributor_fingerprint'] != fingerprint) {
      return false;
    }
    final grant = decoded['consent_grant_id'];
    if (grant != currentGrant && grant != originalGrant) return false;
    final local = decoded['local_dataset_id'];
    final dataset = decoded['dataset_key'];
    if (local is! String || dataset is! String) return false;
    final localOk = local == currentLocal
        ? dataset == currentDataset
        : retired.contains(local) && dataset.isNotEmpty;
    if (!localOk) return false;
    final connection = decoded['connection_id'];
    final epoch = decoded['writer_epoch'];
    if (connection is! String || connection.trim().isEmpty) return false;
    if (epoch is! int || epoch > currentEpoch) return false;
    try {
      return v3NormalQueueScope(
            namespace: namespace,
            owner: owner,
            local: local,
            context: {
              'dataset_key': dataset,
              'consent_grant_id': grant,
              'connection_id': connection,
              'writer_epoch': epoch,
            },
          ) ==
          item['scope'];
    } on ArgumentError {
      return false;
    }
  }

  static String? _retiredQueueScope(
    String namespace,
    String owner,
    String local,
    Map<String, Object?> context,
  ) {
    try {
      return v3NormalQueueScope(
        namespace: namespace,
        owner: owner,
        local: local,
        context: context,
      );
    } on ArgumentError {
      return null;
    }
  }

  static Future<Set<String>> _retiredLocals(
    Transaction tx,
    String local,
  ) async {
    final out = <String>{};
    final rows = await tx.query(
      'meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: ['dataset_history'],
      limit: 1,
    );
    if (rows.isEmpty) return out;
    try {
      final decoded = jsonDecode(rows.first['value'] as String);
      if (decoded is! List) return out;
      for (final entry in decoded) {
        if (entry is! Map) return const <String>{};
        final id = entry['dataset_id'];
        if (id == null) continue;
        if (id is! String) return const <String>{};
        if (id.isEmpty || id == local) continue;
        out.add(id);
      }
    } on FormatException {
      return out;
    }
    return out;
  }
}

final class _QueueVerdict {
  const _QueueVerdict._(this.matches, this.reason);
  static const match = _QueueVerdict._(true, null);
  const _QueueVerdict.reject(ReconfirmationQueueReason reason)
    : this._(false, reason);
  final bool matches;
  final ReconfirmationQueueReason? reason;
}

/// Retains the original proof across the prefs/SQL publication boundary.
final class _OfficialSaveProgress {
  const _OfficialSaveProgress(
    this.id,
    this.oldIdentity,
    this.pending,
    this.scope,
  );
  final String id, oldIdentity, pending, scope;

  static String scopeFor(
    ReconfirmationRecord record,
    _ReapprovalSql sql,
    String storageDigest,
    int configuration,
    String? credential,
  ) => reconfirmationDigest('official_save_scope', [
    record.encoded,
    sql.stampWithoutProgress,
    storageDigest,
    configuration,
    credential,
  ]);

  static _OfficialSaveProgress? parse(String? raw) {
    final value = AccessEvidence.decode(raw);
    if (value?['purpose'] != 'same_official_save' ||
        !reconfirmationMatch(reconfirmationV4, value?['id']) ||
        value?['old_proof'] is! String ||
        value?['pending'] is! String ||
        !(value!['pending'] as String).startsWith('pending:') ||
        !isStatusVerificationRecord(value['pending'] as String) ||
        !reconfirmationMatch(reconfirmationHash, value['scope'])) {
      return null;
    }
    return _OfficialSaveProgress(
      value['id'] as String,
      value['old_proof'] as String,
      value['pending'] as String,
      value['scope'] as String,
    );
  }
}

/// A marker survives a SQL rollback after prefs publication. Only the same
/// installed scope and either side of that publication may resume the attempt.
final class _MaintenanceProgress {
  _MaintenanceProgress(
    this.attempt,
    this.scopeDigest,
    this.before,
    this.queue,
    this.at,
  );
  final String attempt, scopeDigest, before, queue;
  final int at;

  static String scope(
    ReconfirmationRecord record,
    _ReapprovalSql sql,
    LegacyOwnerLogin login,
    String storageDigest,
    int configuration,
  ) => reconfirmationDigest('maintenance_scope', [
    record.encoded,
    sql.stampWithoutProgress,
    login.identity,
    login.sessionId,
    storageDigest,
    configuration,
  ]);

  static String encode({
    required String attempt,
    required String scope,
    required String? proof,
    required String queue,
    required DateTime successfulAt,
  }) => jsonEncode({
    'v': 2,
    'purpose': 'maintain_current_connection',
    'attempt_id': attempt,
    'scope_digest': scope,
    'previous_proof': reconfirmationDigest('maintenance_proof', proof),
    'queue_owner': reconfirmationDigest('maintenance_queue', queue),
    'successful_at': successfulAt.millisecondsSinceEpoch,
  });

  static _MaintenanceProgress? parse(String? raw) {
    if (raw == null) return null;
    final value = jsonDecode(raw);
    const fields = {
      'v',
      'purpose',
      'attempt_id',
      'scope_digest',
      'previous_proof',
      'queue_owner',
      'successful_at',
    };
    if (value is! Map ||
        !reconfirmationKeys(value, fields) ||
        value['v'] is! int ||
        value['v'] != 2 ||
        value['purpose'] != 'maintain_current_connection' ||
        !reconfirmationMatch(reconfirmationV4, value['attempt_id']) ||
        !reconfirmationMatch(reconfirmationHash, value['scope_digest']) ||
        !reconfirmationMatch(reconfirmationHash, value['previous_proof']) ||
        !reconfirmationMatch(reconfirmationHash, value['queue_owner']) ||
        value['successful_at'] is! int ||
        (value['successful_at'] as int) <= 0) {
      return null;
    }
    return _MaintenanceProgress(
      value['attempt_id'] as String,
      value['scope_digest'] as String,
      value['previous_proof'] as String,
      value['queue_owner'] as String,
      value['successful_at'] as int,
    );
  }

  bool matches({
    required ReconfirmationRecord record,
    required _ReapprovalSql sql,
    required LegacyOwnerLogin session,
    required String storageDigest,
    required int configuration,
    required String? identityRaw,
    required Map<String, Object?>? proof,
    required String queueOwner,
  }) =>
      scopeDigest ==
          scope(record, sql, session, storageDigest, configuration) &&
      queue == reconfirmationDigest('maintenance_queue', queueOwner) &&
      (before == reconfirmationDigest('maintenance_proof', identityRaw) ||
          (proof?['last_success_at'] == at &&
              proof?['upload_verified'] == true &&
              proof?['reconfirmation_id'] == record.confirmationId &&
              proof?['reconfirmation_denial'] == sql.meta[_revision] &&
              controlV2Canonical(proof?['context']) ==
                  controlV2Canonical(sql.context)));
}

/// A local interruption record. Its fields alone do not authorize access.
final class PostBindReapprovalProgress {
  PostBindReapprovalProgress._(Map value) : fields = Map.unmodifiable(value);
  final Map<String, Object?> fields;

  bool permits({
    required bool active,
    required int revision,
    required String verifiedAt,
    required int proofDenial,
    required String proofRevision,
    required String proofVerifiedAt,
  }) {
    final started = int.parse(fields['denial_revision'] as String);
    final previous = int.parse(fields['previous_denial_revision'] as String);
    if (verifiedAt != fields['activated_verified_at']) return false;
    final matchesPrevious =
        proofDenial == previous &&
        proofVerifiedAt == fields['previous_verified_at'];
    final matchesPublished =
        proofDenial == started &&
        proofVerifiedAt == verifiedAt &&
        proofRevision == fields['access_revision'];
    if (!matchesPrevious && !matchesPublished) return false;
    return active
        ? revision == started
        : revision > started && revision > proofDenial;
  }

  static PostBindReapprovalProgress? parse(String? raw) {
    if (raw == null) return null;
    final value = jsonDecode(raw);
    if (value is! Map ||
        !reconfirmationKeys(value, {
          'v',
          'purpose',
          'approval_digest',
          'confirmation_id',
          'attempt_id',
          'db_incarnation',
          'login_instance',
          'connection_id',
          'writer_epoch',
          'denial_revision',
          'access_revision',
          'previous_denial_revision',
          'previous_verified_at',
          'activated_verified_at',
        }) ||
        value['v'] is! int ||
        value['v'] != 1 ||
        value['purpose'] != reapprovalProgressKey ||
        !reconfirmationMatch(reconfirmationHash, value['approval_digest']) ||
        !reconfirmationMatch(reconfirmationV4, value['attempt_id']) ||
        !reconfirmationMatch(reconfirmationUuid, value['confirmation_id']) ||
        !reconfirmationMatch(reconfirmationUuid, value['db_incarnation']) ||
        !reconfirmationMatch(reconfirmationUuid, value['login_instance']) ||
        !reconfirmationMatch(reconfirmationUuid, value['connection_id']) ||
        value['writer_epoch'] is! int ||
        (value['writer_epoch'] as int) < 1 ||
        !reconfirmationUtc(value['previous_verified_at']) ||
        !reconfirmationUtc(value['activated_verified_at']) ||
        value['access_revision'] != value['denial_revision']) {
      return null;
    }
    final previous = PostBindReapproval._revisionNumber(
      value['previous_denial_revision'],
    );
    final next = PostBindReapproval._revisionNumber(value['denial_revision']);
    if (previous == null || next == null || previous > next) return null;
    return PostBindReapprovalProgress._(value);
  }

  bool matches(
    ReconfirmationRecord record,
    String database,
    String login,
    ReconfirmationBinding binding,
  ) =>
      fields['approval_digest'] ==
          sha256.convert(utf8.encode(record.encoded)).toString() &&
      fields['confirmation_id'] == record.confirmationId &&
      fields['db_incarnation'] == database &&
      fields['login_instance'] == login &&
      fields['connection_id'] == binding.connection &&
      fields['writer_epoch'] == binding.epoch;
}
