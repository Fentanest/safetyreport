import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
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
import '../upload/community_uploader.dart'
    show
        legacyUploadLiveStates,
        legacyUploadScopePredicate,
        legacyUploadStatesIn;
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
                  origin?.writerEpoch == oldContext['writer_epoch']))) {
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
}

final class _ReapprovalSql {
  _ReapprovalSql(
    this.meta,
    this.context,
    this.authority,
    this.receipts,
    this.queueMatches,
  );
  final Map<String, String?> meta;
  final Map<String, Object?> context;
  final AuthAuthoritySnapshot? authority;
  final List<String> receipts;
  final bool queueMatches;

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
      final recoveringCloud =
          cloudRecovery &&
          context['state'] == 'inactive' &&
          context['inactive_reason'] == 'cloud_unavailable';
      return _ReapprovalSql(
        meta,
        context,
        authority,
        receipts,
        !maintenance ||
            await _samePendingQueue(
              tx,
              meta['local_dataset_id'],
              owner,
              context,
              meta[reconfirmationFenceKey]!,
              retiredLocalDatasets: _retiredLocalDatasets(
                await store.meta('dataset_history', tx),
                meta['local_dataset_id'],
              ),
              officialSave: officialSave,
              recoveringCloud: recoveringCloud,
            ),
      );
    }

    return transaction == null ? store.transaction(read) : read(transaction);
  }

  /// `meta.dataset_history` 에 기록된, 지금은 쓰지 않는 local_dataset_id.
  /// 회전(`CommunityStore.rotateDataset`)이 이전 id 를 여기에 남긴다.
  /// 읽을 수 없거나 형식이 틀리면 빈 집합을 돌려준다 — 물러난 행을 넓게
  /// 받아 주지 않고 지금처럼 거절하는 쪽(fail-closed)으로 둔다.
  static Set<String> _retiredLocalDatasets(String? raw, String? current) {
    if (raw == null) return const <String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <String>{};
      final ids = <String>{};
      for (final row in decoded) {
        if (row is! Map) return const <String>{};
        final id = row['dataset_id'];
        if (id == null) continue;
        if (id is! String) return const <String>{};
        if (id.isNotEmpty && id != current) ids.add(id);
      }
      return ids;
    } catch (_) {
      return const <String>{};
    }
  }

  /// 회전으로 물러난 local_dataset_id 의 v3 대기 scope. v3 sender 는 자기
  /// scope(`scope=?`)만 drain 하므로 이 scope 의 pending 행은 보낼 수 없다.
  /// 계산이 실패하면 그 scope 는 빼지 않는다(fail-closed).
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
    } catch (_) {
      return null;
    }
  }

  static Future<bool> _samePendingQueue(
    Transaction tx,
    String? local,
    String owner,
    Map<String, Object?> context,
    String rawFence, {
    required Set<String> retiredLocalDatasets,
    required bool officialSave,
    required bool recoveringCloud,
  }) async {
    final fingerprint = normalContributor(owner);
    final epoch = context['writer_epoch'];
    if (local == null ||
        context['contributor_fingerprint'] != fingerprint ||
        context['connection_id'] is! String ||
        epoch is! int ||
        context['dataset_key'] is! String ||
        context['consent_grant_id'] is! String) {
      return false;
    }
    final fence = jsonDecode(rawFence) as Map;
    final remote = (fence['remote_scopes'] as List).single as Map;
    final namespace = remote['namespace'] as String;
    final original = (remote['context'] as Map).cast<String, Object?>();
    final originalEpoch = original['writer_epoch'];
    // Maintenance (including officialSave and cloudRecovery) can run on a
    // reclaimed/later writer whose older takeover queues are retained verbatim.
    final recovered = original['connection_id'] != context['connection_id'];
    if (recovered &&
        (remote['owner'] != owner ||
            original['contributor_fingerprint'] != fingerprint ||
            original['dataset_key'] != context['dataset_key'] ||
            original['connection_id'] is! String ||
            originalEpoch is! int ||
            (!officialSave && originalEpoch >= epoch) ||
            original['consent_grant_id'] is! String)) {
      return false;
    }
    // A plain maintenance candidate must not appear while an earlier writer
    // still has unsent queue work. Cloud recovery / official save keep those
    // rows on purpose, but in plain maintenance an earlier writer's
    // pending/retry/in-flight row has to be dead-lettered or superseded first
    // (d370 host test). Blocked rows are the design-retained leftovers that
    // issue 176 tolerates.
    final plainMaintenance = !officialSave && !recoveringCloud;
    const currentWriter =
        '(j.connection_id IS ? AND j.writer_epoch IS ? AND j.consent_grant_id IS ?)';
    const earlierWriters = '''
      (j.connection_id IS ? AND j.writer_epoch IS ? AND j.consent_grant_id IS ?)
      OR (j.connection_id IS NOT NULL AND length(j.connection_id)>0
        AND typeof(j.writer_epoch)='integer'
        AND j.writer_epoch>? AND j.writer_epoch<?
        AND (j.consent_grant_id IS ? OR j.consent_grant_id IS ?))''';
    final earlier = plainMaintenance
        ? '''(o.state NOT IN ${legacyUploadStatesIn(legacyUploadLiveStates)}
            AND ($earlierWriters))'''
        : '($earlierWriters)';
    final triple = '($currentWriter OR $earlier)';
    final tripleArgs = <Object?>[
      context['connection_id'],
      context['writer_epoch'],
      context['consent_grant_id'],
      original['connection_id'],
      original['writer_epoch'],
      original['consent_grant_id'],
      original['writer_epoch'],
      context['writer_epoch'],
      context['consent_grant_id'],
      original['consent_grant_id'],
    ];
    final foreign = recovered
        ? await tx.rawQuery(
            '''SELECT 1 FROM outbox o LEFT JOIN source_journal j ON j.event_id=o.event_id
               WHERE o.state!='dead_letter' AND
               (j.event_id IS NULL OR NOT (
                 (j.local_dataset_id IS ?
                   AND j.project_namespace IS ? AND j.contributor_fingerprint IS ?
                   AND j.dataset_key IS ? AND ($triple))
                 ${retiredLocalDatasets.isEmpty ? '' : '''OR (
                   j.local_dataset_id IS NOT NULL
                   AND j.local_dataset_id IN (${List.filled(retiredLocalDatasets.length, '?').join(',')})
                   AND j.project_namespace IS ? AND j.contributor_fingerprint IS ?
                   AND (
                     NOT (
                       (o.state IN ${legacyUploadStatesIn(legacyUploadLiveStates)}
                         OR (o.state IN $clientUpgradeRevivableOutboxStatesIn
                           AND o.last_error_code IS ?))
                       AND $legacyUploadScopePredicate
                       AND (j.blocked_reason IS NULL OR j.blocked_reason=''
                         OR j.blocked_reason IS ?)
                     )
                     OR (j.dataset_key IS ? AND ($triple))
                   )
                 )'''}
               )) LIMIT 1''',
            [
              local,
              namespace,
              fingerprint,
              context['dataset_key'],
              ...tripleArgs,
              if (retiredLocalDatasets.isNotEmpty) ...[
                ...retiredLocalDatasets,
                namespace,
                fingerprint,
                clientUpgradeOutboxErrorCode,
                namespace,
                fingerprint,
                context['connection_id'],
                context['consent_grant_id'],
                clientUpgradeJournalBlockedReason,
                context['dataset_key'],
                ...tripleArgs,
              ],
            ],
          )
        : await tx.rawQuery(
            '''SELECT 1 FROM outbox o LEFT JOIN source_journal j ON j.event_id=o.event_id
        WHERE o.state!='dead_letter' AND
        (j.event_id IS NULL OR (j.local_dataset_id=? AND NOT
          (j.project_namespace IS ? AND j.contributor_fingerprint IS ? AND j.dataset_key IS ?
          AND j.connection_id IS ? AND j.writer_epoch IS ? AND j.consent_grant_id IS ?)))
        LIMIT 1''',
      [
        local,
        namespace,
        fingerprint,
        context['dataset_key'],
        context['connection_id'],
        context['writer_epoch'],
        context['consent_grant_id'],
      ],
    );
    if (foreign.isNotEmpty) return false;
    final tables = await tx.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_source_queue'",
    );
    if (tables.isEmpty) return true;
    final expected = v3NormalQueueScope(
      namespace: namespace,
      owner: owner,
      local: local,
      context: context,
    );
    if (!recovered) {
      return (await tx.rawQuery(
        "SELECT 1 FROM v3_source_queue WHERE delivery='pending' AND scope!=? LIMIT 1",
        [expected],
      )).isEmpty;
    }
    final originalScope = v3NormalQueueScope(
      namespace: namespace,
      owner: owner,
      local: local,
      context: original,
    );
    // The v3 sender drains only its own scope (`scope=?`), and the legacy→v3
    // handoff copies only rows whose local_dataset_id is the live one, so a
    // pending row kept in a rotated-away dataset's scope can never be sent.
    // Those scopes are excluded from the mismatch, using the two writers the
    // maintenance check knows (live and original context).
    // Plain maintenance leaves out the capture-link witness: a foreign-scope
    // pending v3 row from an intermediate writer is unsent work and has to be
    // superseded before maintenance (d370 host test). Cloud recovery / official
    // save keep the witness because they are recovering those retained queues.
    final scopes = <String>[expected, originalScope];
    for (final retired in retiredLocalDatasets) {
      for (final scope in [
        _retiredQueueScope(namespace, owner, retired, context),
        _retiredQueueScope(namespace, owner, retired, original),
      ]) {
        if (scope != null && !scopes.contains(scope)) scopes.add(scope);
      }
    }
    final hasLinks = (await tx.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_client_state'",
    )).isNotEmpty;
    final useWitness = hasLinks && !plainMaintenance;
    final grant = context['consent_grant_id'] as String;
    final dataset = context['dataset_key'] as String;
    // A previous takeover is eligible only for its original durable queue item.
    // The link authorizes retaining the row in its existing scope.
    const witness = r'''
      AND NOT EXISTS (
        SELECT 1 FROM source_journal j
        JOIN v3_client_state s
          ON s.scope=?
          AND s.key='capture_link:' || q.scope || ':' || j.event_id
        WHERE j.project_namespace IS ? AND j.local_dataset_id IS ?
          AND j.contributor_fingerprint IS ? AND j.dataset_key IS ?
          AND j.consent_grant_id IS ? AND j.source_report_id IS q.source_id
          AND CASE WHEN json_valid(s.value) THEN
            json_extract(s.value, '$.scope') IS ?
            AND json_extract(s.value, '$.queue_item_id') IS q.item_id
          ELSE 0 END
      )''';
    final args = [
      ...scopes,
      if (useWitness) ...[
        v3StateScope(owner: owner, dataset: dataset, local: local),
        namespace,
        local,
        fingerprint,
        dataset,
        grant,
        normalObligationScope(ShareUploadScope(
          projectNamespace: namespace,
          ownerId: owner,
          datasetKey: dataset,
          localDatasetId: local,
          consentGrantId: grant,
        )),
      ],
    ];
    return (await tx.rawQuery(
      "SELECT 1 FROM v3_source_queue q WHERE q.delivery='pending' "
      "AND q.scope NOT IN (${List.filled(scopes.length, '?').join(',')}) "
      "${useWitness ? witness : ''} LIMIT 1",
      args,
    )).isEmpty;
  }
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
