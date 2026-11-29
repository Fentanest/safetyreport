import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../../services/app_prefs_keys.dart';
import '../../services/community_auth_service.dart';
import '../../services/file_storage.dart';
import '../../services/local_db_service.dart';
import '../campaign/control/legacy_adoption_intake.dart';
import '../campaign/control/legacy_owner_scope.dart';
import '../creation_scope_record.dart';
import '../gate/gate_state.dart' show datasetKeyForOfficialId;
import '../community_store.dart';
import '../gate/account_change_contract.dart';
import '../gate/access_evidence.dart';
import '../reconfirmation/reconfirmation_record.dart';
import '../installation_identity_port.dart';
import 'auth_commit_fence.dart';
import 'pending_account_change.dart';
import '../sharing/sharing_status.dart' show readLocalCaptureOriginFrom;

const sameAccountResolutionKey = 'official_account_same_account_resolution_v1';

/// Produced only by proving the installed owner and these actual files.
final class SameAccountOwnerProof {
  const SameAccountOwnerProof._(this.resolution, this._shared, this._identity);
  final SameAccountResolution resolution;
  final String _shared, _identity;

  Future<bool> matchesIn(DatabaseExecutor db) async {
    final database = db is Transaction ? db.database : db as Database;
    return database.path == _shared &&
        await DatabaseFiles.identity(File(_shared)) == _identity &&
        await resolution.matchesOriginal(
          CommunityStore.attached(database),
          db,
          beforeFirstBinding: true,
        );
  }
}

/// A completed, installation-bound acknowledgment of one original sharing
/// hold. It is not access evidence and has no server mutation or writer effect.
final class SameAccountResolution {
  SameAccountResolution._(this.encoded, this._fields);

  final String encoded;
  final Map<String, Object?> _fields;

  String get pendingDigest => _fields['pending'] as String;
  String get sealDigest => (_fields['seal'] as Map)['digest'] as String;
  String get dataset => _fields['dataset'] as String;

  static String loginDigest(LegacyOwnerLogin login) =>
      reconfirmationDigest('same_account_session', [
        login.owner,
        login.member,
        login.connectedAt,
        login.project,
        login.sessionId,
      ]);

  static Future<SameAccountResolution> seal(Map<String, Object?> fields) async {
    final unsigned = {
      'v': 1,
      'purpose': sameAccountNoCleanupPurpose,
      ...fields,
    };
    final digest = reconfirmationDigest('same_account_resolution_v1', unsigned);
    final mac = await reconfirmationChannel.invokeMethod<String>(
      'sealOfficialAccountReconfirmation',
      {'digest': digest},
    );
    return parse(
      jsonEncode({
        ...unsigned,
        'seal': {'digest': digest, 'mac': mac},
      }),
    );
  }

  static SameAccountResolution parse(String encoded) {
    final raw = jsonDecode(encoded);
    if (!reconfirmationKeys(raw, {
          'v',
          'purpose',
          'operation',
          'change',
          'pending',
          'dataset',
          'target',
          'official_epoch',
          'local',
          'work',
          'source',
          'installation',
          'pin',
          'files',
          'session',
          'database',
          'config',
          'prefs_rev',
          'denial',
          'denial_reason',
          'server',
          'checked_at',
          'binding_revision',
          'confirmed_at',
          'seal',
        }) ||
        raw is! Map ||
        jsonEncode(raw) != encoded ||
        raw['v'] is! int ||
        raw['v'] != 1 ||
        raw['purpose'] != sameAccountNoCleanupPurpose ||
        ![
          'operation',
          'change',
          'local',
          'installation',
          'binding_revision',
        ].every((key) => reconfirmationMatch(reconfirmationUuid, raw[key])) ||
        ![
          'pending',
          'dataset',
          'target',
          'official_epoch',
          'pin',
          'files',
          'session',
          'server',
        ].every((key) => reconfirmationMatch(reconfirmationHash, raw[key])) ||
        (raw['database'] != null &&
            !reconfirmationMatch(reconfirmationUuid, raw['database'])) ||
        ![
          'work',
          'source',
          'prefs_rev',
          'denial',
        ].every((key) => reconfirmationGeneration(raw[key])) ||
        raw['denial'] == null ||
        raw['denial'] == '0' ||
        !{
          'reauth_required',
          'writer_superseded',
        }.contains(raw['denial_reason']) ||
        (raw['config'] != null &&
            (raw['config'] is! int || (raw['config'] as int) < 0)) ||
        !reconfirmationUtc(raw['checked_at']) ||
        !reconfirmationUtc(raw['confirmed_at'])) {
      throw const FormatException('same_account_resolution_invalid');
    }
    final checkedAt = DateTime.parse(raw['checked_at'] as String);
    final confirmedAt = DateTime.parse(raw['confirmed_at'] as String);
    final seal = raw['seal'];
    final unsigned = Map<String, Object?>.from(raw)..remove('seal');
    if (confirmedAt.isBefore(checkedAt) ||
        !confirmedAt.isBefore(checkedAt.add(const Duration(minutes: 5))) ||
        !reconfirmationKeys(seal, {'digest', 'mac'}) ||
        seal is! Map ||
        !reconfirmationMatch(reconfirmationHash, seal['mac']) ||
        seal['digest'] !=
            reconfirmationDigest('same_account_resolution_v1', unsigned)) {
      throw const FormatException('same_account_resolution_invalid');
    }
    return SameAccountResolution._(
      encoded,
      Map.unmodifiable(raw.cast<String, Object?>()),
    );
  }

  static Future<SameAccountResolution?> readCurrent(
    CommunityStore store, {
    CommunityAuthService? auth,
    bool allowUnbound = false,
  }) async {
    final raw = await store.meta(sameAccountResolutionKey);
    if (raw == null) return null;
    final receipt = parse(raw);
    final login = await (auth ?? CommunityAuthService.configuredProvider)
        ?.readExistingAccountChangeLogin();
    if (login == null ||
        (!allowUnbound && login.tag == null) ||
        !await receipt.matchesOriginal(
          store,
          store.db,
          beforeFirstBinding: login.tag == null,
        )) {
      return null;
    }
    if (!allowUnbound) {
      final d = await store.meta('db_incarnation');
      if (d == null) return null;
      final authority = await AuthCommitFence(
        store: store,
        dbUuid: d,
      ).readAuthority();
      if (authority?.phase != AuthPhase.stable ||
          authority?.ownerId != login.owner ||
          authority?.loginInstance != login.tag) {
        return null;
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final username = prefs.getString(AppPrefsKeys.standaloneUsername);
    if (username == null || username.trim().isEmpty) return null;
    final personal = await CreationScopeRecord.canonicalizeOwnerDb(
      await LocalDbService.getDbPath(),
    );
    final shared = await CreationScopeRecord.canonicalizeOwnerDb(store.path);
    if (await const OwnerLegacyIntakeReader().readReconfirmationMember(
              personal,
            ) !=
            login.member ||
        !await receipt.matchesOwner(
          login: login,
          currentDataset: datasetKeyForOfficialId(username),
          shared: shared,
          personal: personal,
          personalIdentity: await DatabaseFiles.identity(File(personal)),
          sharedIdentity: await DatabaseFiles.identity(File(shared)),
        )) {
      return null;
    }
    return receipt;
  }

  /// Foreground uses the ordinary sharing gate. Background can participate
  /// only after that gate has verified and recorded a current writer/origin.
  Future<bool> allowsOrdinaryUpload(CommunityStore store) async {
    final prefs = await SharedPreferences.getInstance();
    final auth = CommunityAuthService.instance;
    final binding = await AccessBinding.current(
      store,
      prefs,
      auth: auth,
      namespace: projectNamespace(auth.config.supabaseUrl),
    );
    if (binding == null ||
        binding.dataset != dataset ||
        binding.context['state'] != 'active' ||
        await AccessEvidence(
              store,
              prefs,
            ).valid(binding, DateTime.now(), upload: true) ==
            null) {
      return false;
    }
    final origin = await readLocalCaptureOriginFrom(store.db);
    return origin.isKnownGrant &&
        origin.ownerId == binding.sessionOwnerId &&
        origin.localDatasetId == binding.local &&
        origin.datasetKey == binding.dataset &&
        origin.dbIncarnation == binding.database &&
        origin.connectionId == binding.context['connection_id'] &&
        origin.writerEpoch == binding.context['writer_epoch'] &&
        origin.consentGrantId == binding.context['consent_grant_id'];
  }

  Future<bool> verify() async =>
      await reconfirmationChannel.invokeMethod<bool>(
        'verifyOfficialAccountReconfirmation',
        Map<String, Object?>.from(_fields['seal'] as Map),
      ) ==
      true;

  Future<bool> matchesOwner({
    required LegacyOwnerLogin login,
    required String currentDataset,
    required String shared,
    required String personal,
    required String personalIdentity,
    required String sharedIdentity,
  }) async {
    if (dataset != currentDataset || loginDigest(login) != _fields['session']) {
      return false;
    }
    final install = await InstallationIdentityPort.inspectExisting();
    if (install is! InstallationIdentityPresent ||
        install.installId != _fields['installation']) {
      return false;
    }
    if (reconfirmationFilesDigest(
          install.installId,
          personal,
          personalIdentity,
          shared,
          sharedIdentity,
        ) !=
        _fields['files']) {
      return false;
    }
    final pin = _fields['database'] == null
        ? await reconfirmationChannel.invokeMethod<String>(
            'readReconfirmationOriginPin',
          )
        : reconfirmationDigest('account_change_bound_store', [
            install.installId,
            _fields['database'],
            shared,
            sharedIdentity,
          ]);
    if (pin != _fields['pin']) return false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs.get('native_config_generation') == _fields['config'] &&
        await verify();
  }

  Future<SameAccountOwnerProof?> checkBeforeBinding({
    required LegacyOwnerLogin login,
    required String currentDataset,
    required String shared,
    required String personal,
    required String personalIdentity,
    required String sharedIdentity,
  }) async {
    if (!await matchesOwner(
      login: login,
      currentDataset: currentDataset,
      shared: shared,
      personal: personal,
      personalIdentity: personalIdentity,
      sharedIdentity: sharedIdentity,
    )) {
      return null;
    }
    return SameAccountOwnerProof._(this, shared, sharedIdentity);
  }

  /// Revalidate the exact old fence and every old receipt on the caller's
  /// existing snapshot. This does not classify any other inventory entries.
  Future<bool> matchesOriginal(
    CommunityStore store,
    DatabaseExecutor db, {
    required bool beforeFirstBinding,
  }) async {
    if (await store.meta(sameAccountResolutionKey, db) != encoded ||
        !await matchesPending(
          store,
          db,
          beforeFirstBinding: beforeFirstBinding,
        )) {
      return false;
    }
    return true;
  }

  Future<bool> matchesPending(
    CommunityStore store,
    DatabaseExecutor db, {
    required bool beforeFirstBinding,
  }) async {
    if (await store.meta(reconfirmationKey, db) != null ||
        await store.meta(reapprovalProgressKey, db) != null ||
        await store.meta('revoke_pending', db) != null ||
        await store.meta('local_dataset_id', db) != _fields['local'] ||
        await store.meta('work_generation', db) != _fields['work'] ||
        await store.meta('source_generation', db) != _fields['source']) {
      return false;
    }
    final fence = await store.meta(reconfirmationFenceKey, db);
    if (fence == null) return false;
    final old = jsonDecode(fence);
    if (old is! Map ||
        old['change_id'] != _fields['change'] ||
        old['target_digest'] != _fields['target'] ||
        old['remote_disposition'] != 'pending') {
      return false;
    }
    final receipts = await db.query(
      'meta',
      columns: ['key', 'value'],
      where:
          "key GLOB 'official_account_change_receipt:*' OR key GLOB 'deletion_pending:*'",
      orderBy: 'key',
    );
    final values = <String, String>{};
    for (final row in receipts) {
      final key = row['key'];
      final value = row['value'];
      if (key is! String ||
          !key.startsWith(reconfirmationReceiptPrefix) ||
          value is! String) {
        return false;
      }
      values[key] = value;
    }
    if (pendingAccountChangeDigest(fence, values) != pendingDigest) {
      return false;
    }
    if (!beforeFirstBinding) return true;
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return await store.meta('access_denial_revision_v1', db) ==
            _fields['denial'] &&
        await store.meta('access_explicit_denial_v1', db) ==
            _fields['denial_reason'] &&
        prefs.get('community_access_revision_v1') == _fields['prefs_rev'] &&
        reconfirmationDigest(
              'same_account_official_epoch',
              prefs.get(AppPrefsKeys.officialSessionEpoch),
            ) ==
            _fields['official_epoch'];
  }
}
