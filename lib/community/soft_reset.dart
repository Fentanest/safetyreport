import 'gate/status_read_cache.dart';
import '../services/app_storage_scope.dart';
import '../services/native_work_scheduler.dart';
import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart' show Transaction;
import 'package:workmanager/workmanager.dart';
import '../services/community_auth_config.dart';
import '../services/community_auth_service.dart';
import '../services/db_optimize.dart';
import '../services/maintenance_service.dart';
import '../services/standalone_auth_service.dart';
import '../services/sync_engine.dart';
import '../services/sync_operation_admission.dart';
import 'auth/auth_commit_fence.dart' show AuthSessionWriterLatch;
import 'community_store.dart';
import 'consent_history.dart';
import 'diagnostics/runtime_diagnostics.dart';
import 'gate/community_account_client.dart';
import 'raw_backfill_runtime.dart';
import 'upload/upload_controller.dart';
import 'upload_hooks.dart';

class CommunityReset {
  static const retryTask = 'communityConsentRevokeRetry';
  static const retryName = 'community-consent-revoke-retry';
  static const writerRegistrationBlockKey =
      'community_writer_registration_block_v1';
  static Timer? _timer;
  static bool _attempting = false;
  static Future<Map<String, dynamic>?> pending(CommunityStore store) async {
    final value = await store.meta('revoke_pending');
    return value == null
        ? null
        : (jsonDecode(value) as Map).cast<String, dynamic>();
  }

  static Future<void> stopWork(CommunityStore store) async {
    await SyncOperationAdmission.cancelAll(store);
    SyncEngine.stop();
    DbOptimize.requestStop();
    MaintenanceService.stopForAccount();
    StandaloneAuthService.stopKeepAlive();
    RawBackfillRuntime.stop();
    CommunityUploadController.instance.stop();
    await store.deactivateContext('consent_revoked');
    await CommunityUploadHooks.cancelBackgroundJobsNow();
  }

  static Future<void> begin(
    CommunityStore store,
    String? grant, {
    CommunityAuthService? auth,
    CommunityAccountClient? client,
  }) async {
    final service = auth ?? CommunityAuthService.instance,
        account = await (auth ?? CommunityAuthService.instance)
            .sessionFingerprint();
    if (account == null) throw StateError('withdrawal_requires_session');
    await ConsentHistory(store).event(
      account,
      'consent_required',
      'local-revoke',
      grant: grant,
      localRevoke: true,
    );
    if (await pending(store) == null) {
      await store.setMeta(
        'revoke_pending',
        jsonEncode({
          'grant_id': grant,
          'account': account,
          // The Kakao member who asked. If the server deletes this account
          // (Kakao unlink, D282-1) the same member returns with a NEW account
          // id and can never sign in to this one again ([finishIfRejoined]).
          'kakao_id': await service.sessionKakaoId(),
          'session_connected_at': await service.sessionConnectedAt(),
          'display_name': service.state.value.account?.displayName,
          'attempts': 0,
          'next_attempt_at': 0,
        }),
      );
    }
    await stopWork(store);
    resumePending(store, auth: service, client: client);
    await scheduleRetry(store: store);
  }

  static void resumePending(
    CommunityStore store, {
    CommunityAuthService? auth,
    CommunityAccountClient? client,
  }) {
    _timer ??= Timer.periodic(
      const Duration(seconds: 30),
      (_) => unawaited(
        attempt(store, auth: auth, client: client).catchError((_) => false),
      ),
    );
  }

  static void pauseForegroundRetry() {
    _timer?.cancel();
    _timer = null;
  }

  /// Test-only: drop the static in-flight flag and timer so one file's
  /// background attempt cannot leak into the next test. Production code
  /// never calls this; tests call it in tearDown.
  @visibleForTesting
  static void resetForTest() {
    _timer?.cancel();
    _timer = null;
    _attempting = false;
  }

  /// Backoff (PC `community_reset.attempt` too): 60s doubling, at most 30 minutes.
  static int backoffSeconds(int attempts) =>
      (60 * (1 << (attempts - 1).clamp(0, 5))).clamp(60, 1800);

  /// Registers the background retry at the persisted backoff time. A worker must not replace the
  /// unique work it is running in ([fromWorker] appends the next run instead).
  static Future<void> scheduleRetry({
    CommunityStore? store,
    bool fromWorker = false,
    Duration? delay,
  }) async {
    var wait = delay ?? const Duration(minutes: 1);
    if (delay == null && store != null) {
      final item = await pending(store);
      final at = (item?['next_attempt_at'] as num? ?? 0).toDouble();
      final left = at - DateTime.now().millisecondsSinceEpoch / 1000;
      if (left > 60) wait = Duration(seconds: left.ceil());
    }
    try {
      await const NativeWorkScheduler().registerOneOffTask(
        retryName,
        retryTask,
        initialDelay: wait,
        constraints: Constraints(networkType: NetworkType.connected),
        existingWorkPolicy: fromWorker
            ? ExistingWorkPolicy.append
            : ExistingWorkPolicy.replace,
      );
    } catch (_) {}
  }

  static Future<bool> attempt(
    CommunityStore store, {
    CommunityAuthService? auth,
    CommunityAccountClient? client,
    bool force = false,
    bool fromWorker = false,
  }) async {
    if (_attempting) return false;
    final item = await pending(store);
    if (item == null) {
      _timer?.cancel();
      _timer = null;
      return true;
    }
    // The server already confirmed this transition. A failed startup replay
    // keeps the local ticket for the next startup, without another revoke RPC.
    final account = item['account'];
    final history = ConsentHistory(store);
    if (account is String &&
        await history.hasCleanupForCurrentWithdrawal(account)) {
      pauseForegroundRetry();
      return false;
    }
    if (!force &&
        DateTime.now().millisecondsSinceEpoch / 1000 <
            (item['next_attempt_at'] as num? ?? 0)) {
      // Too early (the work was woken before its backoff ended): respect it and queue the right time.
      if (fromWorker) await scheduleRetry(store: store, fromWorker: true);
      return false;
    }
    final service = auth ?? CommunityAuthService.instance;
    final generation = await store.meta('work_generation') ?? '0';
    if (_attempting) return false;
    _attempting = true;
    Future<bool> stillPending() async {
      final latest = await pending(store);
      return latest != null &&
          latest['account'] == item['account'] &&
          await service.sessionFingerprint() == item['account'] &&
          (await store.meta('work_generation') ?? '0') == generation;
    }

    final owner = 'revoke:${newUuidV4()}';
    var acquired = false;
    try {
      acquired = await store.acquireLease(
        'revoke',
        owner,
        const Duration(minutes: 2),
      );
      if (!acquired) return false;
      if (await service.sessionFingerprint() != item['account']) {
        if (!await _rejoinedSameMember(item, service)) return false;
        await complete(store, auth: service, keepSession: true);
        return true;
      }
      final token = await service.getAccessToken();
      if (token == null) throw StateError('withdrawal_session_required');
      final cfg = CommunityAuthConfig.fromEnvironment;
      final accountClient =
          client ??
          CommunityAccountClient(
            statusReads: StatusReadCache.shared,
            supabaseUrl: cfg.supabaseUrl,
            publishableKey: cfg.publishableKey,
          );
      var grant = item['grant_id'] as String?;
      if (grant == null) {
        final status = await accountClient.status(accessToken: token);
        if (!await stillPending()) {
          return false;
        }
        final consent = status.raw['consent'];
        if (consent is Map && ['none', 'revoked'].contains(consent['state'])) {
          await complete(
            store,
            auth: service,
            keepSession: await sessionIsFresh(item, service),
          );
          return true;
        }
        grant = status.consentGrantId;
        if (grant == null) throw StateError('withdrawal_confirmation_pending');
        item['grant_id'] = grant;
        await store.setMeta('revoke_pending', jsonEncode(item));
      }
      final result = await accountClient.revokeConsent(
        accessToken: token,
        grantId: grant,
      );
      if (!await stillPending()) {
        return false;
      }
      if (result.lineageActive != false) {
        throw StateError('withdrawal_confirmation_pending');
      }
      await complete(
        store,
        auth: service,
        keepSession: await sessionIsFresh(item, service),
      );
      return true;
    } catch (error) {
      if (!await stillPending()) {
        return false;
      }
      if (error is CommunityAccountError && error.code == 'stale_grant') {
        item['grant_id'] = null;
      }
      item['attempts'] = (item['attempts'] as num? ?? 0).toInt() + 1;
      item['next_attempt_at'] =
          DateTime.now().millisecondsSinceEpoch / 1000 +
          backoffSeconds(item['attempts'] as int);
      await store.setMeta('revoke_pending', jsonEncode(item));
      await scheduleRetry(store: store, fromWorker: fromWorker);
      return false;
    } finally {
      if (acquired) await store.releaseLease('revoke', owner);
      _attempting = false;
    }
  }

  /// The account that asked for the withdrawal is gone on the server: the same
  /// Kakao member is now signed in with a DIFFERENT account id. One Kakao
  /// identity belongs to one server account, so a new id for the same member
  /// only exists after the old account was deleted (D282-1), and deleting it
  /// already removed what the withdrawal was removing. A missing or different
  /// member number on either side is never treated as the same person.
  static Future<bool> _rejoinedSameMember(
    Map<String, dynamic> item,
    CommunityAuthService service,
  ) async {
    final asked = item['kakao_id'];
    final account = await service.sessionFingerprint();
    final member = await service.sessionKakaoId();
    return asked is String &&
        asked.isNotEmpty &&
        member == asked &&
        account != null &&
        account.isNotEmpty &&
        account != item['account'];
  }

  /// Ends a pending withdrawal whose account was deleted while the same Kakao
  /// member signed in again (see [_rejoinedSameMember]). Keeps the new session
  /// and leads to the consent screen, like a withdrawal finished on a fresh
  /// login. Personal reports are not touched. Returns false (nothing changed)
  /// for any other session, so a different member still sees the
  /// "sign in with the withdrawing account" guidance.
  static Future<bool> finishIfRejoined(
    CommunityStore store, {
    CommunityAuthService? auth,
  }) async {
    final item = await pending(store);
    final service = auth ?? CommunityAuthService.instance;
    if (item == null || !await _rejoinedSameMember(item, service)) {
      return false;
    }
    if (_attempting) return false;
    _attempting = true;
    final owner = 'revoke:${newUuidV4()}';
    var acquired = false;
    try {
      acquired = await store.acquireLease(
        'revoke',
        owner,
        const Duration(minutes: 2),
      );
      if (!acquired) return false;
      final latest = await pending(store);
      if (latest == null ||
          jsonEncode(latest) != jsonEncode(item) ||
          (latest['account'] is String &&
              await ConsentHistory(
                store,
              ).hasCleanupForCurrentWithdrawal(latest['account'] as String)) ||
          !await _rejoinedSameMember(latest, service)) {
        return false;
      }
      await complete(store, auth: service, keepSession: true);
      return true;
    } finally {
      if (acquired) await store.releaseLease('revoke', owner);
      _attempting = false;
    }
  }

  /// True when the current session was established after the revoke was requested (a fresh
  /// login made while revoke_pending). Old pending records without the field are never fresh.
  static Future<bool> sessionIsFresh(
    Map<String, dynamic>? item,
    CommunityAuthService service,
  ) async {
    final then = item?['session_connected_at'] as String?;
    final now = await service.sessionConnectedAt();
    return then != null && now != null && then != now;
  }

  /// Replay only the local half of a server-confirmed reset. The original
  /// writer stopped sharing work before saving the cleanup record.
  static Future<void> resumeCleanupAtStartup(
    Future<CommunityStore?> Function() openStore, {
    CommunityAuthService? auth,
    FlutterSecureStorage? storage,
  }) async {
    final List<ConsentResetCleanup> pending;
    final CommunityStore store;
    try {
      pending = await ConsentHistory.pendingResetCleanups(storage: storage);
      if (pending.isEmpty) return;
      store =
          await openStore() ??
          (throw StateError('consent_reset_store_unavailable'));
    } catch (_) {
      _cleanupDiagnostic('consent_reset_resume_failed');
      return;
    }
    final history = ConsentHistory(store, storage: storage);
    for (final cleanup in pending) {
      try {
        if (cleanup.database == null ||
            cleanup.database != await store.meta('db_incarnation')) {
          _cleanupDiagnostic('consent_reset_database_changed');
          continue;
        }
        await _resumeCleanup(
          store,
          history,
          cleanup,
          auth ?? CommunityAuthService.instance,
        );
      } catch (_) {
        _cleanupDiagnostic('consent_reset_resume_failed');
      }
    }
  }

  static void _cleanupDiagnostic(String code) => RuntimeDiagnostics.emit(
    RuntimeDiagEvent.channel,
    RuntimeDiagStage.error,
    code: code,
  );

  static Future<void> _resumeCleanup(
    CommunityStore store,
    ConsentHistory history,
    ConsentResetCleanup cleanup,
    CommunityAuthService auth,
  ) async {
    final account = cleanup.account;
    bool belongsToAnotherAccount(Map<String, Object?>? context) {
      final owner = context?['contributor_fingerprint'];
      return owner != null && owner != account;
    }

    Future<bool> cleanupIsCurrent() async =>
        cleanup.database == await store.meta('db_incarnation') &&
        await history.readResetCleanup(cleanup) != null;

    const connectionKey = 'community_connection_v1';
    final endSession = await AuthSessionWriterLatch().run(() async {
      final session = await auth.strictSessionFingerprint();
      final connection = await history.storage.read(key: connectionKey);
      final binding = connection == null
          ? null
          : CommunityAuthService.parseStoredConnection(connection);
      final result = await store.transaction((tx) async {
        if (cleanup.database != await store.meta('db_incarnation', tx)) {
          throw StateError('consent_reset_database_changed');
        }
        final row = await history.readResetCleanup(cleanup, executor: tx);
        if (row == null) return null;
        final context = await store.context(tx);
        final foreignSession = session != null && session != account;
        final unscoped = !foreignSession && !belongsToAnotherAccount(context);
        final pendingRaw = await store.meta('revoke_pending', tx);
        final pending = pendingRaw == null
            ? null
            : jsonDecode(pendingRaw) as Map;
        final clearPending =
            pending != null &&
            pending['account'] == account &&
            (row['transitions'] as List?)?.length == cleanup.transitionCount;
        // The secure slot has no contributor field. A different account's
        // session can only coexist with a removable slot if the old context
        // still proves the slot's connection identity.
        final deleteConnection =
            connection != null &&
            (unscoped ||
                (binding != null &&
                    context?['contributor_fingerprint'] == account &&
                    const [
                      'connection_id',
                      'dataset_key',
                      'writer_epoch',
                    ].every((key) => context?[key] == binding[key])));
        await _clearResetSql(
          tx,
          account: unscoped ? null : account,
          clearPending: clearPending,
        );
        return (
          deleteConnection: deleteConnection,
          updateCache: unscoped && (pending == null || clearPending),
        );
      });
      if (result == null || !await cleanupIsCurrent()) return false;
      if (result.deleteConnection) {
        final current = await history.storage.read(key: connectionKey);
        if (current != null) {
          if (current != connection) {
            throw StateError('consent_reset_connection_changed');
          }
          await history.storage.delete(key: connectionKey);
        }
      }
      if (result.updateCache &&
          !await _writeResetGateCache(cleanup.keepSession)) {
        throw StateError('consent_reset_gate_cache_unconfirmed');
      }
      return result.updateCache && session == account && !cleanup.keepSession;
    });
    if (endSession) {
      await auth.retireResetSession(
        account,
        cleanupIsCurrent: () async {
          final row = await history.readResetCleanup(cleanup);
          return row != null &&
              (row['local_revoke'] != true ||
                  (row['transitions'] as List?)?.length ==
                      cleanup.transitionCount) &&
              cleanup.database == await store.meta('db_incarnation') &&
              !belongsToAnotherAccount(await store.context()) &&
              await pending(store) == null;
        },
      );
    }
    if (!cleanup.keepSession) {
      await AuthSessionWriterLatch().run(() async {
        if (await cleanupIsCurrent()) await auth.finishResetUnlink(account);
      });
    }
    await history.finishResetCleanup(cleanup);
  }

  static Future<void> _clearResetSql(
    Transaction tx, {
    String? account,
    required bool clearPending,
  }) async {
    await tx.rawUpdate(
      "UPDATE outbox SET state='blocked',last_error_code='consent_revoked',lease_owner=NULL,lease_until=NULL"
      "${account == null ? '' : ' WHERE event_id IN (SELECT event_id FROM source_journal WHERE contributor_fingerprint = ?)'}",
      account == null ? null : [account],
    );
    await tx.delete(
      'context',
      where: account == null ? null : 'contributor_fingerprint = ?',
      whereArgs: account == null ? null : [account],
    );
    if (account == null) {
      await tx.delete('raw_backfill_items');
      await tx.delete(
        'meta',
        where:
            "key IN ('raw_backfill','raw_backfill_retry','raw_login_manual','raw_login_pauses','offline_capture','ingest_status','raw_contract_scope') OR key LIKE 'raw_receipt:%'",
      );
    }
    if (clearPending) {
      await tx.delete('meta', where: 'key = ?', whereArgs: ['revoke_pending']);
    }
  }

  static Future<bool> _writeResetGateCache(bool keepSession) async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.setString(
      'community_gate_cache_v1',
      jsonEncode({
        'state': keepSession ? 'consent_required' : 'kakao_required',
        'owner': null,
        'verified_at': 0,
      }),
    );
  }

  /// [keepSession]: the revoke finished on a login made after it was requested. Everything before
  /// the revoke is cleared, but that session stays and the app goes straight to the consent screen (G4).
  static Future<void> complete(
    CommunityStore store, {
    CommunityAuthService? auth,
    FlutterSecureStorage? storage,
    bool keepSession = false,

    /// How the session ends when it is not kept. Default: [CommunityAuthService.disconnect]
    /// (drops whatever session is stored). A caller that may only end ONE known
    /// session (confirmed Kakao unlink, D290) passes its own; if it throws,
    /// everything before it is already done and safe to repeat.
    Future<void> Function()? endSession,
  }) async {
    await stopWork(store);
    final secureStorage =
        storage ??
        const FlutterSecureStorage(
          aOptions: appSecureStorageOptions,
          iOptions: appIosSecureStorageOptions,
        );
    await secureStorage.delete(key: writerRegistrationBlockKey);
    // The reset consumes the G1 evidence: re-login on the same account reaches the consent
    // screen (G4) instead of resetting again.
    final service = auth ?? CommunityAuthService.instance;
    final account = await service.sessionFingerprint();
    final history = ConsentHistory(store, storage: secureStorage);
    final cleanup = await history.beginResetCleanup(
      account,
      keepSession: keepSession,
    );
    await store.transaction((tx) => _clearResetSql(tx, clearPending: true));
    await secureStorage.delete(key: 'community_connection_v1');
    final saved = await _writeResetGateCache(keepSession);
    if (!keepSession) {
      if (endSession != null) {
        await endSession();
      } else {
        await service.disconnect();
      }
    }
    if (!saved) throw StateError('consent_reset_gate_cache_unconfirmed');
    if (cleanup != null) await history.finishResetCleanup(cleanup);
    _timer?.cancel();
    _timer = null;
    try {
      await const NativeWorkScheduler().cancelByUniqueName(retryName);
    } catch (_) {}
  }
}
