import 'package:sqflite/sqflite.dart' show Transaction;
// Local evidence of a REAL successful status check. Never server authority.
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/app_prefs_keys.dart';
import '../../services/community_auth_service.dart';
import '../../services/community_auth_config.dart';
import '../../services/local_db_service.dart';
import '../community_store.dart';
import '../auth/auth_commit_fence.dart';
import '../update_requirement.dart';
import '../client_notice.dart';
import 'status_verification.dart';
import '../diagnostics/runtime_diagnostics.dart';
import '../cloud_availability.dart';
import '../reconfirmation/reconfirmation_record.dart'
    show reapprovalProgressKey;
import 'gate_state.dart' show datasetKeyForOfficialId;

const processingIdentityKey = 'community_processing_identity_v1';
const accessRevisionKey = 'community_access_revision_v1';
const localAccessLifetime = Duration(days: 7);
const backgroundUploadLifetime = Duration(hours: 24);
const _rejectionKey = 'access_explicit_denial_v1';
const _revisionKey = 'access_denial_revision_v1';

bool withinSuccessfulCheck(int? at, DateTime now, Duration lifetime) {
  if (at == null) return false;
  final age = now.millisecondsSinceEpoch - at;
  return age >= 0 && age <= lifetime.inMilliseconds;
}

String _accessDenialReason(String reason) =>
    reason.replaceFirst(RegExp(r'^(gate:|invalidated:|status:|writer:)'), '');

/// Recorded only because a background path could not confirm access and needs
/// the foreground app to check (community_gate maps every non-explicit state
/// to this). It is D225 "unknown", not a server refusal: sending stays closed
/// through [explicitAccessDenial], but a collection draft does not treat it as
/// a decided denial (D235).
const _unconfirmedAccessReasons = {'needs_foreground'};

/// True only for the named unknown reasons above. A stored value outside the
/// known vocabulary is never unknown.
bool unconfirmedAccessDenial(String reason) =>
    _unconfirmedAccessReasons.contains(_accessDenialReason(reason));

/// A decided denial (logout, revocation, account mismatch, suspension, ...):
/// the send-side union minus the unknown reasons.
bool confirmedAccessDenial(String reason) =>
    explicitAccessDenial(reason) && !unconfirmedAccessDenial(reason);

/// Every reason that closes SENDING (upload, outbox, server admission). This
/// union includes the unknown reasons on purpose (fail-closed).
bool explicitAccessDenial(String reason) {
  final r = _accessDenialReason(reason);
  return const {
    'logout',
    'kakao_required',
    'kakao_reauth_required',
    'auth_required',
    'login_required',
    'kakao_missing',
    'reauth_required',
    'consent_required',
    'consent_revoked',
    'consent_outdated',
    'suspended',
    'contributor_suspended',
    'db_owner_mismatch',
    'official_account_mismatch',
    'official_account_taken',
    'official_account_change_required',
    'writer_superseded',
    'connection_superseded',
    'connection_suspended',
    'update_required',
    'client_upgrade_required',
    'revoke_pending',
    'needs_foreground',
    'ownership_blocked',
    'ownership_excluded',
  }.contains(r);
}

bool _queueFor(Object? queue, Object? owner) =>
    queue is String &&
    owner is String &&
    owner.isNotEmpty &&
    (queue == owner || queue.startsWith('$owner:'));

String _digest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

class AccessBinding {
  AccessBinding({
    this.namespace = 'unconfigured',
    this.confirmedSession,
    this.sessionOwnerId,
    required this.owner,
    required this.memberKey,
    required this.dataset,
    required this.local,
    required this.database,
    required this.login,
    required this.configuration,
    required this.context,
  });
  final String owner, memberKey, dataset, local, database, login;
  final String namespace;
  final String? confirmedSession;
  final String? sessionOwnerId;
  final int configuration;
  final Map<String, Object?> context;
  String get identity => _digest([
    namespace,
    owner,
    memberKey,
    dataset,
    local,
    database,
    login,
    configuration,
  ]);

  static Future<AccessBinding?> current(
    CommunityStore store,
    SharedPreferences prefs, {
    CommunityAuthService? auth,
    Future<String?> Function()? dbOwner,
    String? namespace,
    void Function(String reason)? onBlocked,
  }) async {
    await prefs.reload();
    if (prefs.getString(AppPrefsKeys.appMode) != 'standalone' ||
        prefs.getBool(AppPrefsKeys.standaloneDemoMode) == true ||
        prefs.getBool('user_action.writer_superseded') == true ||
        (await UpdateRequirement.load(prefs)).locked) {
      return null;
    }
    await ClientNotice.load(store);
    if (ClientNotice.current.value?['level'] == 'required') return null;
    final service = auth ?? CommunityAuthService.instance;
    final session = await service.externalAuthSession();
    if (session == null || !session.usable || session.loginInstance == null) {
      return null;
    }
    final owner = await service.sessionFingerprint();
    final member = await service.sessionKakaoId();
    final login = session.loginInstance!;
    final confirmedSession = await service.sessionConnectedAt();
    final official = (prefs.getString(AppPrefsKeys.standaloneUsername) ?? '')
        .trim();
    if (owner == null || member == null || official.isEmpty) return null;
    final personalOwner = await (dbOwner?.call() ?? LocalDbService.dbOwner());
    if (personalOwner != member) {
      if (personalOwner != null && personalOwner.isNotEmpty) {
        onBlocked?.call('db_owner_mismatch');
      }
      return null;
    }
    final ctx = await store.context();
    final dataset = datasetKeyForOfficialId(official);
    final local = await store.meta('local_dataset_id');
    final database = await store.meta('db_incarnation');
    final after = await service.externalAuthSession();
    if (after?.ownerId != session.ownerId ||
        after?.loginInstance != session.loginInstance ||
        after?.usable != true) {
      return null;
    }
    // The personal data owner is the Kakao member, already proven equal above.
    // An INACTIVE context left by a server account that was deleted (Kakao
    // unlink, D282-1) carries the old account fingerprint; the same member
    // signing in again gets a new account id. That is not someone else's data:
    // no binding (the new account must consent again), but no owner denial.
    // An ACTIVE context of another account still blocks.
    if (ctx != null &&
        ctx['state'] == 'active' &&
        ctx['contributor_fingerprint'] != owner) {
      onBlocked?.call('db_owner_mismatch');
    }
    // An inactive row that records no official account (the placeholder
    // [CommunityStore.deactivateContext] inserts after a finished withdrawal
    // deleted the context) is unknown, not a different official account.
    // A recorded different account, or any active context, still blocks.
    if (ctx != null &&
        (ctx['state'] == 'active' || ctx['dataset_key'] != null) &&
        ctx['dataset_key'] != dataset) {
      onBlocked?.call('official_account_mismatch');
    }
    if (ctx == null ||
        ctx['contributor_fingerprint'] != owner ||
        ctx['dataset_key'] != dataset ||
        local == null ||
        database == null ||
        local.isEmpty ||
        database.isEmpty) {
      return null;
    }
    return AccessBinding(
      namespace:
          namespace ??
          projectNamespace(CommunityAuthConfig.fromEnvironment.supabaseUrl),
      owner: owner,
      confirmedSession: confirmedSession,
      sessionOwnerId: session.ownerId,
      memberKey: _digest(member),
      dataset: dataset,
      local: local,
      database: database,
      login: login,
      configuration: prefs.getInt('native_config_generation') ?? 0,
      context: ctx,
    );
  }
}

class AccessAttempt {
  const AccessAttempt(
    this.denial,
    this.work,
    this.local,
    this.database,
    this.nativeRevision, {
    this.statusGeneration,
    this.identityAtStart,
    this.configuration,
    this.username,
  });
  final String denial, work, nativeRevision;
  final String? local, database;
  final String? statusGeneration, identityAtStart;
  final int? configuration;
  final String? username;
}

class AccessEvidence {
  AccessEvidence(this.store, this.prefs);
  final CommunityStore store;
  final SharedPreferences prefs;
  static final changed = ValueNotifier<int>(0);
  static void notifyChanged() => changed.value++;

  /// The old queue had no DB/login stamp. Adopt it only when the genuine G1
  /// proves the same member/dataset/login and no DB rotation has occurred.
  Future<bool> canAdoptLegacyQueue(
    AccessBinding binding,
    Map<String, Object?>? history,
    DateTime now,
  ) async {
    final last = history?['last_g1'];
    if (last is! Map ||
        last['member'] is! String ||
        last['seeded'] == true ||
        _digest(last['member']!) != binding.memberKey ||
        last['dataset'] != binding.dataset ||
        binding.confirmedSession == null ||
        last['session'] != binding.confirmedSession) {
      return false;
    }
    final at = history?['last_success_at'] ?? last['at'];
    if (at is! num ||
        !withinSuccessfulCheck(at.toInt(), now, localAccessLifetime)) {
      return false;
    }
    try {
      final rotations = jsonDecode(await store.meta('dataset_history') ?? '[]');
      return rotations is List && rotations.isEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<bool> historyMatchesLocalDataset(Map<String, Object?>? history) async {
    final last = history?['last_g1'];
    final at = history?['last_success_at'] ?? (last is Map ? last['at'] : null);
    if (at is! num) return false;
    try {
      final rotations = jsonDecode(await store.meta('dataset_history') ?? '[]');
      if (rotations is! List) return false;
      return rotations.every(
        (row) =>
            row is Map &&
            row['rotated_at'] is String &&
            DateTime.tryParse(row['rotated_at'] as String) != null &&
            DateTime.parse(
                  row['rotated_at'] as String,
                ).millisecondsSinceEpoch <=
                at,
      );
    } catch (_) {
      return false;
    }
  }

  Future<AccessAttempt> begin() async {
    await prefs.reload();
    return AccessAttempt(
      await store.meta(_revisionKey) ?? '0',
      await store.meta('work_generation') ?? '0',
      await store.meta('local_dataset_id'),
      await store.meta('db_incarnation'),
      prefs.getString(accessRevisionKey) ?? '0',
      statusGeneration: await store.meta(statusVerificationKey),
      identityAtStart: prefs.getString(processingIdentityKey),
      configuration: prefs.getInt('native_config_generation') ?? 0,
      username: prefs.getString(AppPrefsKeys.standaloneUsername),
    );
  }

  Future<bool> _statusAuthorityBound(Transaction tx, String? database) async {
    if (database == null || database.isEmpty) return false;
    final authority = await AuthCommitFence(
      store: store, dbUuid: database,
    ).readAuthority(tx);
    return authority?.phase == AuthPhase.stable && authority?.dbUuid == database;
  }

  /// Compare the decision and the prior proof before recording an inconclusive
  /// check. A late failure cannot replace an intervening successful status.
  Future<AccessAttempt?> markStatusUnknown(
    AccessAttempt attempt, {
    bool Function()? stillCurrent,
    bool probeWait = false,
    String? expectedProgress,
    Future<void> Function(Transaction)? verifySql,
    Future<void> Function(Transaction, String generation)? writeProgress,
  }) async {
    var changed = false;
    final result = await store.transaction((tx) async {
      await prefs.reload();
      final observed = await store.meta(statusVerificationKey, tx);
      if (stillCurrent?.call() == false ||
          !_sameStatusSettings(attempt) ||
          !statusVerificationMatches(attempt.statusGeneration, observed) ||
          prefs.getString(processingIdentityKey) != attempt.identityAtStart ||
          (prefs.getString(accessRevisionKey) ?? '0') !=
              attempt.nativeRevision ||
          (await store.meta(_revisionKey, tx) ?? '0') != attempt.denial ||
          (await store.meta('work_generation', tx) ?? '0') != attempt.work ||
          await store.meta('db_incarnation', tx) != attempt.database ||
          await store.meta('local_dataset_id', tx) != attempt.local ||
          await store.meta(_rejectionKey, tx) != null ||
          await store.meta('revoke_pending', tx) != null ||
          await store.meta(reapprovalProgressKey, tx) != expectedProgress) {
        return null;
      }
      final context = await store.context(tx);
      if (context?['connection_id'] == null ||
          context?['consent_grant_id'] == null ||
          !await _statusAuthorityBound(tx, attempt.database)) {
        // Old writers can have an incarnation and connection before adoption.
        // Their send path already requires authority, and intake owns their SQL footprint.
        return writeProgress == null ? attempt : null;
      }
      final generation = probeWait
          ? statusVerificationPending(observed)
                ? observed!
                : statusProbeWait(observed)
          : 'pending:${newUuidV4()}';
      await verifySql?.call(tx);
      await writeProgress?.call(tx, generation);
      if (generation != observed) {
        await store.setMeta(statusVerificationKey, generation, tx);
        changed = true;
      }
      return AccessAttempt(
        attempt.denial,
        attempt.work,
        attempt.local,
        attempt.database,
        attempt.nativeRevision,
        statusGeneration: generation,
        identityAtStart: attempt.identityAtStart,
        configuration: attempt.configuration,
        username: attempt.username,
      );
    });
    if (changed) {
      notifyChanged();
    } else if (result == null) {
      RuntimeDiagnostics.backgroundCheck('status_stale');
    }
    return result;
  }

  Future<void> reject(
    String reason, {
    bool Function()? stillCurrent,
    Future<bool> Function(Transaction)? currentSql,
    String? expectedWorkGeneration,
    String? expectedLocal,
    bool preserveUnshared = false,
  }) async {
    if (!explicitAccessDenial(reason) || stillCurrent?.call() == false) return;
    var written = false;
    try {
      await store.transaction((tx) async {
        if (stillCurrent?.call() == false ||
            (currentSql != null && !await currentSql(tx)) ||
            (expectedWorkGeneration != null &&
                (await store.meta('work_generation', tx) ?? '0') !=
                    expectedWorkGeneration) ||
            (expectedLocal != null &&
                await store.meta('local_dataset_id', tx) != expectedLocal)) {
          return;
        }
        final rev =
            (int.tryParse(await store.meta(_revisionKey, tx) ?? '0') ?? 0) + 1;
        await store.setMeta(_revisionKey, '$rev', tx);
        await store.setMeta(_rejectionKey, reason, tx);
        await store.deactivateContext(
          'gate:$reason',
          executor: tx,
          preserveUnshared: preserveUnshared,
        );
        if (stillCurrent?.call() == false) {
          throw StateError('access_scope_changed');
        }
        await prefs.setString(accessRevisionKey, '$rev');
        written = true;
      });
    } catch (_) {
      if (stillCurrent?.call() == false) return;
      // If SQLite cannot record the denial, invalidate the separate cached
      // evidence as well. A late success pins the OLD revision and cannot undo it.
      await prefs.setString(accessRevisionKey, newUuidV4());
      await prefs.setString(
        'community_gate_cache_v1',
        jsonEncode({
          'state': 'invalidated:$reason',
          'verified_at': DateTime.now().millisecondsSinceEpoch,
        }),
      );
      written = true;
    }
    if (written) notifyChanged();
  }

  Future<bool> attemptCurrent(AccessAttempt attempt) async {
    await prefs.reload();
    return _sameStatusSettings(attempt) &&
        (await store.meta(_revisionKey) ?? '0') == attempt.denial &&
        statusVerificationMatches(
          attempt.statusGeneration,
          await store.meta(statusVerificationKey),
        ) &&
        (await store.meta('work_generation') ?? '0') == attempt.work &&
        await store.meta('local_dataset_id') == attempt.local &&
        await store.meta('db_incarnation') == attempt.database &&
        await store.meta('revoke_pending') == null &&
        (prefs.getString(accessRevisionKey) ?? '0') == attempt.nativeRevision;
  }

  bool _sameStatusSettings(AccessAttempt attempt) =>
      attempt.configuration == null ||
      (prefs.getInt('native_config_generation') ?? 0) ==
              attempt.configuration &&
          prefs.getString(AppPrefsKeys.standaloneUsername) == attempt.username;

  /// The caller has verified status + consent + account + personal DB owner.
  /// A denial received after that request started wins, including across engines.
  Future<bool> confirm(
    AccessBinding binding,
    AccessAttempt attempt,
    DateTime successfulAt, {
    required Future<bool> Function() current,
    bool uploadVerified = false,
    bool adoptLegacyQueue = false,
    bool migration = false,
    Future<void> Function(String)? publishIdentity,
    Future<void> Function(String)? publishCache,
    String? reconfirmationId,
    String? reapprovalProgress,
    String? expectedMaintenanceIdentity,
    Future<void> Function(Transaction)? verifySql,
    Future<void> Function(Transaction)? onDenialCleared,
    bool restoreCloudContext = false,
    bool liveStatus = false,
    String? officialSaveId,
    String? verifiedPreviousIdentity,
  }) async {
    if (attempt.local != binding.local ||
        attempt.database != binding.database) {
      return false;
    }
    return store.transaction((tx) async {
      Future<bool> guard() async {
        final pending = await store.meta(reapprovalProgressKey, tx);
        if (pending != reapprovalProgress) return false;
        if (!statusVerificationMatches(
          attempt.statusGeneration,
          await store.meta(statusVerificationKey, tx),
        )) {
          return false;
        }
        if ((await store.meta(_revisionKey, tx) ?? '0') != attempt.denial ||
            (await store.meta('work_generation', tx) ?? '0') != attempt.work ||
            await store.meta('local_dataset_id', tx) != binding.local ||
            await store.meta('db_incarnation', tx) != binding.database ||
            await store.meta('revoke_pending', tx) != null) {
          return false;
        }
        final ctx = await store.context(tx);
        return ctx != null &&
            contextFields.every((key) => ctx[key] == binding.context[key]);
      }

      if (!await guard() || !await current() || !await guard()) return false;
      await verifySql?.call(tx);
      final trackLiveStatus = uploadVerified &&
          liveStatus &&
          await _statusAuthorityBound(tx, attempt.database);
      if (officialSaveId != null &&
          (!trackLiveStatus || migration || restoreCloudContext ||
           reconfirmationId == null || reapprovalProgress == null ||
           verifiedPreviousIdentity == null || verifySql == null ||
           !statusVerificationPending(attempt.statusGeneration))) {
        return false;
      }
      if (restoreCloudContext &&
          (!trackLiveStatus ||
              migration ||
              verifySql == null ||
              !statusVerificationPending(attempt.statusGeneration) ||
              (await store.context(tx))?['inactive_reason'] !=
                  'cloud_unavailable')) {
        return false;
      }
      final verification = await store.meta(statusVerificationKey, tx);
      if (!trackLiveStatus && statusVerificationPending(verification)) {
        return false;
      }
      final cloud = CloudAvailability.shared;
      if (uploadVerified && cloud != null) {
        final until = DateTime.tryParse(await store.meta(cloud.key, tx) ?? '');
        if (until != null && cloud.now().isBefore(until)) return false;
      }
      if (migration && await store.meta(_rejectionKey, tx) != null) {
        return false;
      }
      await prefs.reload();
      if (!_sameStatusSettings(attempt) ||
          (prefs.getString(accessRevisionKey) ?? '0') !=
              attempt.nativeRevision) {
        return false;
      }
      if ((prefs.getInt('native_config_generation') ?? 0) !=
          binding.configuration) {
        return false;
      }
      final hadPrevious = prefs.containsKey(processingIdentityKey);
      if ((reapprovalProgress != null || restoreCloudContext) &&
          prefs.getString(processingIdentityKey) !=
              expectedMaintenanceIdentity) {
        return false;
      }
      final stored = decode(prefs.getString(processingIdentityKey));
      final old = _queueFor(stored?['queue_owner'], stored?['owner'])
          ? stored
          : null;
      if (migration && hadPrevious) return false;
      final cached = decode(prefs.getString('community_gate_cache_v1'));
      final cachedState = cached?['state'];
      if (migration &&
          cachedState is String &&
          (explicitAccessDenial(cachedState) ||
              cachedState.startsWith('invalidated:'))) {
        return false;
      }
      final sameData =
          old != null &&
          old['owner'] == binding.owner &&
          old['member_key'] == binding.memberKey &&
          old['namespace'] == binding.namespace &&
          old['dataset'] == binding.dataset &&
          old['local'] == binding.local &&
          old['database'] == binding.database &&
          old['native_generation'] == binding.configuration;
      // A NEW real normal check may keep personal obligations across re-login
      // of the same member/data. The execution stamp still changes with login/grant.
      final prior = decode(verifiedPreviousIdentity);
      final priorQueue = prior?['queue_owner'];
      if (officialSaveId != null &&
          (!_queueFor(priorQueue, binding.owner) || prior?['owner'] != binding.owner)) {
        return false;
      }
      final queueOwner = officialSaveId != null
          ? priorQueue
          : old?['identity'] == binding.identity || (!migration && sameData)
          ? old!['queue_owner']
          : (!hadPrevious && adoptLegacyQueue
                ? binding.owner
                : '${binding.owner}:${binding.identity}');
      final confirmedStatus = trackLiveStatus ? 'confirmed:${newUuidV4()}' : null;
      final value = jsonEncode({
        'version': 1,
        'official_save_id': ?officialSaveId,
        if (confirmedStatus != null) ...{
          'status_verification': confirmedStatus,
          'status_denial_revision': attempt.denial,
          'status_work_generation': attempt.work,
          'status_auth_generation': (await AuthCommitFence(
            store: store, dbUuid: binding.database,
          ).readAuthority(tx))?.generation,
        },
        'access_revision': attempt.nativeRevision,
        'namespace': binding.namespace,
        'owner': binding.owner,
        'queue_owner': queueOwner,
        'identity': binding.identity,
        'member_key': binding.memberKey,
        'dataset': binding.dataset,
        'local': binding.local,
        'database': binding.database,
        'login': binding.login,
        'native_generation': binding.configuration,
        'last_success_at': successfulAt.millisecondsSinceEpoch,
        'context': restoreCloudContext
            ? {...binding.context, 'state': 'active', 'inactive_reason': null}
            : binding.context,
        'upload_verified': uploadVerified && !migration,
        if (!migration &&
            uploadVerified &&
            (reconfirmationId != null ||
                (sameData &&
                    old['login'] == binding.login &&
                    old['reconfirmation_id'] is String &&
                    old['reconfirmation_denial'] == attempt.denial &&
                    old['context'] is Map &&
                    contextFields.every(
                      (key) =>
                          (old['context'] as Map)[key] == binding.context[key],
                    ))))
          'reconfirmation_id': reconfirmationId ?? old!['reconfirmation_id'],
        if (reconfirmationId != null ||
            (sameData &&
                old['reconfirmation_id'] is String &&
                old['reconfirmation_denial'] == attempt.denial))
          'reconfirmation_denial': attempt.denial,
      });
      if (publishIdentity != null) {
        await publishIdentity(value);
      } else if (!await prefs.setString(processingIdentityKey, value)) {
        throw StateError('verified_identity_not_saved');
      }
      await prefs.reload();
      if (!_sameStatusSettings(attempt) ||
          (prefs.getString(accessRevisionKey) ?? '0') !=
              attempt.nativeRevision) {
        return false;
      }
      if (!migration) {
        // A real success and its cache are published with the same proof. An
        // older denial cannot remain over a newer normal result after restart.
        final cacheValue = jsonEncode({
          'state': 'ok',
          'owner': binding.owner,
          'verified_at': successfulAt.millisecondsSinceEpoch,
          'last_success_at': successfulAt.millisecondsSinceEpoch,
        });
        if (publishCache != null) {
          await publishCache(cacheValue);
        } else if (!await prefs.setString(
          'community_gate_cache_v1',
          cacheValue,
        )) {
          throw StateError('verified_status_not_saved');
        }
        await prefs.reload();
        if (!_sameStatusSettings(attempt) ||
            (prefs.getString(accessRevisionKey) ?? '0') !=
                attempt.nativeRevision) {
          return false;
        }
        if ((onDenialCleared != null || restoreCloudContext) &&
            (!await guard() || !await current())) {
          return false;
        }
        if ((reapprovalProgress != null || restoreCloudContext) &&
            prefs.getString(processingIdentityKey) != value) {
          return false;
        }
        await tx.delete('meta', where: 'key=?', whereArgs: [_rejectionKey]);
        await onDenialCleared?.call(tx);
        if (restoreCloudContext) {
          if (await tx.update(
                'context',
                {'state': 'active', 'inactive_reason': null},
                where:
                    "id=1 AND state='inactive' AND inactive_reason='cloud_unavailable'",
              ) !=
              1) {
            throw StateError('status_context_changed');
          }
          await tx.delete(
            'meta',
            where: 'key=?',
            whereArgs: ['offline_capture'],
          );
        }
        if (trackLiveStatus) {
          await store.setMeta(
            statusVerificationKey,
            confirmedStatus!,
            tx,
          );
        }
      }
      return true;
    });
  }

  static Map<String, Object?>? decode(String? raw) {
    try {
      final value = raw == null ? null : jsonDecode(raw);
      return value is Map ? value.cast<String, Object?>() : null;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, Object?>?> valid(
    AccessBinding binding,
    DateTime now, {
    bool upload = false,
  }) async {
    await prefs.reload();
    if (binding.namespace == 'unconfigured' || binding.namespace.isEmpty) {
      return null;
    }
    if (await store.meta(_rejectionKey) != null ||
        (upload && await hasPendingStatusVerification(store.db)) ||
        await store.meta(reapprovalProgressKey) != null ||
        await store.meta('revoke_pending') != null ||
        prefs.getBool('user_action.writer_superseded') == true ||
        (await UpdateRequirement.load(prefs)).locked) {
      return null;
    }
    await ClientNotice.load(store);
    if (ClientNotice.current.value?['level'] == 'required') return null;
    final cache = decode(prefs.getString('community_gate_cache_v1'));
    if (cache?['state'] is String &&
        (explicitAccessDenial(cache!['state'] as String) ||
            (cache['state'] as String).startsWith('invalidated:'))) {
      return null;
    }
    final proof = decode(prefs.getString(processingIdentityKey));
    if (proof == null ||
        proof['version'] != 1 ||
        !_queueFor(proof['queue_owner'], binding.owner) ||
        proof['identity'] != binding.identity ||
        proof['access_revision'] !=
            (prefs.getString(accessRevisionKey) ?? '0') ||
        proof['owner'] != binding.owner ||
        proof['last_success_at'] is! int ||
        !withinSuccessfulCheck(
          proof['last_success_at'] as int,
          now,
          upload ? backgroundUploadLifetime : localAccessLifetime,
        )) {
      return null;
    }
    if (upload) {
      final ctx = proof['context'];
      if (proof['upload_verified'] != true ||
          ctx is! Map ||
          !contextFields.every((key) => ctx[key] == binding.context[key])) {
        return null;
      }
    }
    return proof;
  }

  /// Capture a status publication for upload. A prefs write from an
  /// uncommitted or rolled-back SQL publication cannot match its UUID.
  Future<({String generation, String proof, int verifiedAt})?>
  readUploadStatus(DateTime now) async {
    final auth = CommunityAuthService.instance;
    final binding = await AccessBinding.current(
      store, prefs, auth: auth, namespace: projectNamespace(auth.config.supabaseUrl),
    );
    if (binding == null || binding.context['state'] != 'active') return null;
    final proof = await valid(binding, now, upload: true);
    final raw = prefs.getString(processingIdentityKey);
    final generation = proof?['status_verification'];
    final verifiedAt = proof?['last_success_at'];
    if (generation is! String ||
        statusVerificationPending(generation) ||
        verifiedAt is! int ||
        raw == null ||
        decode(raw)?['status_verification'] != generation) {
      return null;
    }
    final same = await store.transaction((tx) async {
      final ctx = await store.activeContext(tx);
      final authority = await AuthCommitFence(
        store: store, dbUuid: binding.database,
      ).readAuthority(tx);
      return ctx != null &&
          contextFields.every((key) => ctx[key] == binding.context[key]) &&
          await store.meta(statusVerificationKey, tx) == generation &&
          (await store.meta(_revisionKey, tx) ?? '0') ==
              proof?['status_denial_revision'] &&
          (await store.meta('work_generation', tx) ?? '0') ==
              proof?['status_work_generation'] &&
          await store.meta(_rejectionKey, tx) == null &&
          await store.meta('revoke_pending', tx) == null &&
          await store.meta(reapprovalProgressKey, tx) == null &&
          await store.meta('local_dataset_id', tx) == binding.local &&
          await store.meta('db_incarnation', tx) == binding.database &&
          authority?.phase == AuthPhase.stable &&
          authority?.ownerId == binding.sessionOwnerId &&
          authority?.loginInstance == binding.login &&
          authority?.dbUuid == binding.database &&
          authority?.generation == proof?['status_auth_generation'];
    });
    await prefs.reload();
    if (!same ||
        prefs.getString(processingIdentityKey) != raw ||
        (prefs.getInt('native_config_generation') ?? 0) != binding.configuration ||
        datasetKeyForOfficialId(prefs.getString(AppPrefsKeys.standaloneUsername) ?? '') !=
            binding.dataset ||
        (prefs.getString(accessRevisionKey) ?? '0') != proof?['access_revision'] ||
        prefs.getBool('user_action.writer_superseded') == true) {
      return null;
    }
    return (generation: generation, proof: raw, verifiedAt: verifiedAt);
  }

  Future<String?> rejection() async {
    final denied = await store.meta(_rejectionKey);
    if (denied != null) return denied;
    await prefs.reload();
    final state = decode(prefs.getString('community_gate_cache_v1'))?['state'];
    return state is String &&
            (explicitAccessDenial(state) || state.startsWith('invalidated:'))
        ? state
        : null;
  }

  Future<int?> lastSuccess() async =>
      decode(prefs.getString(processingIdentityKey))?['last_success_at']
          as int?;
}
