import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../../services/app_prefs_keys.dart';
import '../../services/app_version.dart';
import '../../services/runner_legacy_transfer_evidence.dart';
import '../campaign/control/legacy_adoption.dart';
import '../../services/community_auth_service.dart';
import '../../services/file_storage.dart';
import '../auth/auth_commit_fence.dart';
import '../campaign/control/control_v2_codec.dart';
import '../campaign/control/legacy_adoption_intake.dart';
import '../campaign/control/legacy_owner_scope.dart';
import '../campaign/control/ownership.dart';
import '../client_notice.dart';
import '../community_store.dart';
import '../creation_scope_record.dart';
import '../gate/access_evidence.dart';
import '../gate/community_account_client.dart';
import '../gate/gate_state.dart';
import '../installation_identity_port.dart';
import '../ownership/admission.dart';
import '../sharing/sharing_status.dart';
import '../update_requirement.dart';
import '../v3/normal_observation.dart';
import 'reconfirmation_record.dart';

const _denial = 'access_explicit_denial_v1';
const _revision = 'access_denial_revision_v1';
const _origin = 'sharing_capture_origin_v1';
const _changed = AuthFenceWait('reconfirmation_changed');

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
  final _ReapprovalSql _sql;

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

  static Future<PostBindReapproval?> read({
    required CommunityStore store,
    required CommunityAuthService auth,
    required ReconfirmationRecord record,
    required String username,
    required String personal,
    required OwnerLegacyIntakeReader reader,
  }) async {
    try {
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
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (!await _settingsPermit(prefs, username, store)) return null;
      final configuration = prefs.getInt('native_config_generation') ?? 0;
      final proof = AccessEvidence.decode(
        prefs.getString(processingIdentityKey),
      );
      final accessRevision = prefs.getString(accessRevisionKey);
      final authRevision = auth.accountIdentityRevision;
      final session = await auth.readPostBindReapprovalSession();
      if (session == null || proof == null) return null;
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
          record.subject['login'] != _originalLogin(login) ||
          !await reader.isCompletedReapprovalPersonalScope(
            personal,
            shared,
            login.member,
          )) {
        return null;
      }
      final past = proof['context'];
      final pastDenial = _revisionNumber(proof['reconfirmation_denial']);
      if (pastDenial == null ||
          _revisionNumber(proof['access_revision']) == null ||
          proof['version'] != 1 ||
          proof['reconfirmation_id'] != record.confirmationId ||
          proof['upload_verified'] != true ||
          proof['owner'] != fingerprint ||
          proof['namespace'] != login.project ||
          proof['dataset'] != dataset ||
          proof['local'] != local ||
          proof['login'] != tag ||
          proof['native_generation'] != configuration ||
          proof['last_success_at'] is! int ||
          (proof['last_success_at'] as int) < 0 ||
          past is! Map ||
          past['state'] != 'active' ||
          past['inactive_reason'] != null ||
          !reconfirmationUtc(past['verified_at'])) {
        return null;
      }

      final sql = await _ReapprovalSql.read(store, record, login.owner);
      final database = sql.meta['db_incarnation'];
      final rev = sql.meta[_revision];
      final next = _revisionNumber(rev);
      if (database == null ||
          next == null ||
          rev != accessRevision ||
          sql.meta[_denial] != 'kakao_required' ||
          sql.meta['revoke_pending'] != null ||
          sql.meta['local_dataset_id'] != local ||
          sql.meta['work_generation'] != record.subject['work_generation'] ||
          sql.meta['source_generation'] !=
              record.subject['source_generation'] ||
          sql.meta[reconfirmationKey] != record.encoded ||
          proof['database'] != database) {
        return null;
      }

      final memberKey = sha256
          .convert(utf8.encode(jsonEncode(login.member)))
          .toString();
      final previousBinding = AccessBinding(
        namespace: login.project,
        owner: fingerprint,
        memberKey: memberKey,
        dataset: dataset,
        local: local as String,
        database: database,
        login: tag,
        configuration: configuration,
        context: Map<String, Object?>.from(past),
      );
      final control = sql.meta[ownershipUploadKey(database, login.owner)];
      if (proof['member_key'] != memberKey ||
          proof['identity'] != previousBinding.identity ||
          !_matchesQueue(proof['queue_owner'], fingerprint) ||
          (control != null &&
              AccountUploadControl.parse(jsonDecode(control)).blocked)) {
        return null;
      }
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

      final fence = sql.meta[reconfirmationFenceKey];
      final receiptKey = _ReapprovalSql.receiptKey(record);
      final receipt = sql.meta[receiptKey];
      if (fence == null ||
          receipt == null ||
          !record.matchesOriginal(fence, receiptKey, receipt)) {
        return null;
      }
      final remote =
          ((jsonDecode(fence)['remote_scopes'] as List).single) as Map;
      final effects = (jsonDecode(receipt)['effects'] as List).single as Map;
      final stored = {
        ...effects['after'] as Map,
        'inactive_reason': reconfirmationInactiveReason(record.denialReason),
      };
      final oldContext = remote['context'] as Map;
      if (remote['owner'] != login.owner ||
          remote['namespace'] != login.project ||
          reconfirmationDigest('scope', [remote, stored]) !=
              record.original['scope'] ||
          _originalFields.any((key) => past[key] != oldContext[key]) ||
          past['contributor_fingerprint'] != fingerprint ||
          past['dataset_key'] != dataset ||
          past['source_app'] != 'safetyreport-mobile' ||
          past['source_mode'] != 'standalone') {
        return null;
      }
      final binding = (
        owner: login.owner,
        dataset: dataset,
        connection: past['connection_id'] as String,
        grant: past['consent_grant_id'] as String,
        epoch: past['writer_epoch'] as int,
        sourceApp: past['source_app'] as String,
        sourceMode: past['source_mode'] as String,
        policy: past['policy_version'] as String,
        policyHash: past['consent_text_sha256'] as String,
      );
      if ((record.fields['server'] as Map)['connection'] !=
              reconfirmationDigest('connection', binding.connection) ||
          session.connectionId != binding.connection ||
          session.dataset != dataset ||
          session.epoch != binding.epoch ||
          session.project != login.project) {
        return null;
      }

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
          origin?.connectionId != binding.connection ||
          origin?.writerEpoch != binding.epoch) {
        return null;
      }
      final ctx = sql.context;
      final active = ctx['state'] == 'active' && ctx['inactive_reason'] == null;
      final inactive =
          ctx['state'] == 'inactive' &&
          ctx['inactive_reason'] == 'gate:kakao_required';
      final at = ctx['verified_at'];
      if ((!active && !inactive) ||
          !reconfirmationUtc(at) ||
          controlV2Canonical({
                ...ctx,
                'state': 'active',
                'inactive_reason': null,
                'verified_at': past['verified_at'],
              }) !=
              controlV2Canonical(past)) {
        return null;
      }
      final progress = PostBindReapprovalProgress.parse(
        sql.meta[reapprovalProgressKey],
      );
      if (sql.meta[reapprovalProgressKey] != null && progress == null) {
        return null;
      }
      if (progress != null &&
          !progress.matches(record, database, tag, binding)) {
        return null;
      }
      final eligibleTimeline = progress == null
          ? !active && next > pastDenial && at == past['verified_at']
          : progress.permits(
              active: active,
              revision: next,
              verifiedAt: at as String,
              proofDenial: pastDenial,
              proofRevision: proof['access_revision'] as String,
              proofVerifiedAt: past['verified_at'] as String,
            );
      if (!eligibleTimeline) return null;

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
        ),
        configuration: configuration,
        authRevision: authRevision,
        previousDenial: '$pastDenial',
        previousVerifiedAt: past['verified_at'] as String,
        prefs: prefs,
        auth: auth,
        storageDigest: session.storageDigest,
        sql: sql,
      );
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    } on StateError {
      return null;
    }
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
    CommunityStore store,
  ) async =>
      username.trim().isNotEmpty &&
      prefs.getString(AppPrefsKeys.appMode) == 'standalone' &&
      prefs.getString(AppPrefsKeys.standaloneUsername) == username &&
      prefs.getBool(AppPrefsKeys.standaloneDemoMode) != true &&
      prefs.getBool(AppPrefsKeys.communityOwnerQuarantined) != true &&
      prefs.getBool('user_action.writer_superseded') != true &&
      !(await UpdateRequirement.load(prefs)).locked &&
      !await _lockedNotice(store);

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
      storageDigest == other.storageDigest &&
      previousDenial == other.previousDenial &&
      previousVerifiedAt == other.previousVerifiedAt &&
      _sql.stamp == other._sql.stamp;

  Future<bool> currentPrefs() async {
    await prefs.reload();
    return auth.accountIdentityRevision == authRevision &&
        prefs.getString(accessRevisionKey) == attempt.nativeRevision &&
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
    if ((await _ReapprovalSql.read(store, record, login.owner, tx)).stamp !=
        expected.stamp) {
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
  _ReapprovalSql(this.meta, this.context, this.authority, this.receipts);
  final Map<String, String?> meta;
  final Map<String, Object?> context;
  final AuthAuthoritySnapshot? authority;
  final List<String> receipts;

  String get stamp =>
      controlV2Canonical([meta, context, authority?.row, receipts]);
  static String receiptKey(ReconfirmationRecord record) =>
      '$reconfirmationReceiptPrefix${record.original['operation_id']}';

  static Future<_ReapprovalSql> read(
    CommunityStore store,
    ReconfirmationRecord record,
    String owner, [
    Transaction? transaction,
  ]) async {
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
      return _ReapprovalSql(
        meta,
        await store.context(tx) ?? const {},
        authority,
        receipts,
      );
    }

    return transaction == null ? store.transaction(read) : read(transaction);
  }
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
