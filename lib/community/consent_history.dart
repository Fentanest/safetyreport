import 'auth/shared_scope_assessment.dart' show SharingWorkAdmission;
import '../services/app_storage_scope.dart';
import '../services/app_prefs_keys.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'community_store.dart';
import 'gate/gate_policy.dart';
import 'gate/access_evidence.dart' show explicitAccessDenial;

typedef ConsentResetCleanup = ({
  String account,
  String id,
  bool keepSession,
  int? transitionCount,
  String? database,
});

typedef ResetSqlProgress = ({String? connection, String? gateCache});

/// Account-scoped status transitions in app secure storage, outside report DB
/// exports/backups. This is local history, never server authorization or a claim
/// of tamper-proof storage on a compromised device.
class ConsentHistory {
  ConsentHistory(this.store, {FlutterSecureStorage? storage})
    : storage = storage ?? _defaultStorage;
  static const _defaultStorage = FlutterSecureStorage(
    aOptions: appSecureStorageOptions,
    iOptions: appIosSecureStorageOptions,
  );
  final CommunityStore store;
  final FlutterSecureStorage storage;
  // Retaining a fresh login cannot satisfy an unfinished disconnect.
  static const _keepSessionCleanup = 'reset_keep_session_cleanup';
  static const _endSessionCleanup = 'reset_end_session_cleanup';
  static final _cleanupIdPattern = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );
  static final _resetDigest = RegExp(r'^[0-9a-f]{64}$');
  static const resetSqlReceiptPrefix = 'reset_sql_committed_v1:';

  static String _resetSqlReceiptKey(ConsentResetCleanup cleanup) =>
      '$resetSqlReceiptPrefix${cleanup.account}:${cleanup.keepSession ? 'keep' : 'end'}';

  static Map<String, Object?> _sqlProgressWire(ResetSqlProgress progress) => {
    'connection': progress.connection,
    'gate_cache': progress.gateCache,
  };

  static ResetSqlProgress _readSqlProgress(Object? value) {
    if (value is! Map ||
        value.length != 2 ||
        !value.containsKey('connection') ||
        !value.containsKey('gate_cache')) {
      throw const FormatException('sharing_restart_reset_sql_progress');
    }
    final connection = value['connection'], cache = value['gate_cache'];
    if ((connection != null &&
            (connection is! String || !_resetDigest.hasMatch(connection))) ||
        (cache != null &&
            (cache is! String ||
                (cache.isNotEmpty && !_resetDigest.hasMatch(cache))))) {
      throw const FormatException('sharing_restart_reset_sql_progress');
    }
    return (connection: connection as String?, gateCache: cache as String?);
  }

  static ({String id, ResetSqlProgress progress}) _readSqlReceipt(String raw) {
    final value = jsonDecode(raw);
    if (value is! Map ||
        value.length != 2 ||
        value['id'] is! String ||
        !_cleanupIdPattern.hasMatch(value['id'] as String)) {
      throw const FormatException('sharing_restart_reset_sql_receipt');
    }
    return (
      id: value['id'] as String,
      progress: _readSqlProgress(value['sql_done']),
    );
  }

  static void validateResetSqlReceipt(String key, String value) {
    if (!RegExp(r'^[0-9a-f]{32}:(keep|end)$')
        .hasMatch(key.substring(resetSqlReceiptPrefix.length))) {
      throw const FormatException('sharing_restart_reset_sql_receipt_key');
    }
    _readSqlReceipt(value);
  }

  static bool _cleaning(Map<String, Object?> row) =>
      row.containsKey(_keepSessionCleanup) ||
      row.containsKey(_endSessionCleanup);

  static String key(String account) => 'community_consent_history_v1:$account';
  static bool storedWithdrawalPending(String raw) {
    final row = jsonDecode(raw);
    if (row is! Map<String, Object?> ||
        row.isEmpty ||
        !row.keys.every(const {
          'local_revoke', 'suspended', 'accepted_explicitly',
          'catchup_lineage_changed', 'g1_seeded', 'result', 'consent_state',
          'grant_id', 'catchup_grant', 'transitions', 'reset_completed_at',
          'reset_completed_transition_count', _keepSessionCleanup, _endSessionCleanup,
          'last_g1', 'last_success_at',
          'status',
        }.contains) ||
        (row.containsKey('status') && row['status'] is! Map) ||
        [
          'local_revoke',
          'suspended',
          'accepted_explicitly',
          'catchup_lineage_changed',
          'g1_seeded',
        ].any((key) => row.containsKey(key) && row[key] is! bool) ||
        (row.containsKey('result') &&
            (!_storedText(row['result']) || row['local_revoke'] is! bool)) ||
        [
          'consent_state',
          'grant_id',
          'catchup_grant',
        ].any((key) => row[key] != null && !_storedText(row[key]))) {
      throw const FormatException('sharing_restart_consent');
    }
    final transitions = row['transitions'];
    if (row.containsKey('transitions') &&
        (transitions is! List ||
            transitions.any(
              (entry) =>
                  entry is! Map ||
                  !entry.keys.every(const {
                    'state', 'source', 'at', 'consent_state', 'grant_id',
                  }.contains) ||
                  !_storedText(entry['state']) ||
                  !_storedText(entry['source']) ||
                  (entry['consent_state'] != null &&
                      !_storedText(entry['consent_state'])) ||
                  (entry['grant_id'] != null && !_storedText(entry['grant_id'])) ||
                  entry['at'] is! String ||
                  DateTime.tryParse(entry['at'] as String) == null,
            ))) {
      throw const FormatException('sharing_restart_consent_history');
    }
    final reset = row['reset_completed_at'];
    final resetAt = reset is String ? DateTime.tryParse(reset) : null;
    if (row.containsKey('reset_completed_at') && resetAt == null) {
      throw const FormatException('sharing_restart_consent_reset');
    }
    final completedCount = row['reset_completed_transition_count'];
    if (row.containsKey('reset_completed_transition_count') &&
        (resetAt == null ||
            transitions is! List ||
            transitions.isEmpty ||
            completedCount is! int ||
            completedCount < 1 ||
            completedCount > transitions.length)) {
      throw const FormatException('sharing_restart_consent_reset');
    }
    final verified = row['last_g1'];
    final lastSuccess = row['last_success_at'];
    final verifiedAt = verified is Map ? verified['at'] : null;
    // Before 2.7.0, the writer stored the timestamp only inside last_g1.
    final legacyG1 =
        verified is Map &&
        !verified.containsKey('session') &&
        !verified.containsKey('migrated');
    final hasG1 =
        row.containsKey('last_g1') || row.containsKey('last_success_at');
    if (hasG1 &&
        (verified is! Map ||
            !verified.keys.every(const {
              'at', 'member', 'dataset', 'session', 'seeded', 'migrated',
            }.contains) ||
            verifiedAt is! int ||
            verifiedAt < 0 ||
            (row.containsKey('last_success_at')
                ? lastSuccess is! int || verifiedAt != lastSuccess
                : !legacyG1) ||
            !_storedText(verified['member']) ||
            !verified.containsKey('dataset') ||
            (verified['dataset'] != null && !_storedText(verified['dataset'])) ||
            (verified['session'] != null && !_storedText(verified['session'])) ||
            (verified.containsKey('seeded') && verified['seeded'] != true) ||
            (verified.containsKey('migrated') && verified['migrated'] != true))) {
      throw const FormatException('sharing_restart_consent_confirmation');
    }
    final explicitAcceptance =
        row['accepted_explicitly'] == true && row['local_revoke'] == false;
    if (!row.containsKey('result') &&
        !hasG1 &&
        resetAt == null &&
        !explicitAcceptance) {
      throw const FormatException('sharing_restart_consent_history');
    }
    // event() writes its effective result and the new tail together.
    // acceptedExplicitly/markG1/clearG1 do not rewrite those fields.
    if (transitions is List) {
      if (transitions.isEmpty || !row.containsKey('result')) {
        throw const FormatException('sharing_restart_consent_tail');
      }
      final latest = transitions.last as Map;
      if (latest['state'] != row['result'] ||
          (latest.containsKey('consent_state') &&
              latest['consent_state'] != row['consent_state']) ||
          (latest.containsKey('grant_id') && latest['grant_id'] != row['grant_id'])) {
        throw const FormatException('sharing_restart_consent_tail');
      }
    }
    if ((row['catchup_lineage_changed'] == true && row['catchup_grant'] == null) ||
        (row['suspended'] == true && row['result'] != 'suspended') ||
        (row['local_revoke'] == true && row['result'] == 'ok')) {
      throw const FormatException('sharing_restart_consent_conflict');
    }
    if (_cleaning(row)) {
      for (final key in [_keepSessionCleanup, _endSessionCleanup]) {
        if (!row.containsKey(key)) continue;
        _readCleanup(row[key], transitions);
      }
      return true;
    }
    if (row['result'] == 'revoke_pending') return true;
    if (row['local_revoke'] != true) return false;
    // Do not link a prior reset_completed_at to a later revoke by wall-clock
    // order (device clock jumps can place an earlier completion ahead of a new
    // local-revoke). Legacy records without a transition-count binding stay
    // pending; completed resets are bound to the original transition count.
    if (resetAt == null ||
        completedCount is! int ||
        transitions is! List ||
        completedCount != transitions.length) {
      return true;
    }
    return false;
  }

  static bool _storedText(Object? value) => value is String && value.isNotEmpty;

  Future<Map<String, Object?>?> latest(String account) async {
    final raw = await storage.read(key: key(account));
    if (raw == null) return null;
    return (jsonDecode(raw) as Map).cast<String, Object?>();
  }

  static final Map<String, Future<void>> _writes = {};
  static String _leaseName(String account) => 'consent-history:$account';

  Future<void> _write(
    String account,
    Future<void> Function() body, {
    Future<bool> Function(Transaction)? tryStatusRefresh,
  }) {
    final previous = _writes[account] ?? Future<void>.value();
    final operation = previous.then((_) async {
      final lease = _leaseName(account), owner = newUuidV4();
      const duration = Duration(seconds: 30);
      if (tryStatusRefresh != null &&
          await store.transaction((tx) async {
            // Use the same lock as consent transitions. A no-op or timestamp
            // refresh completes before the lease becomes visible to readers.
            if (!await store.acquireLease(
              lease,
              owner,
              duration,
              executor: tx,
            )) {
              return false;
            }
            final done = await tryStatusRefresh(tx);
            await store.releaseLease(lease, owner, tx);
            return done;
          })) {
        return;
      }
      var acquired = false;
      for (var attempt = 0; attempt < 100; attempt++) {
        if (await store.acquireLease(lease, owner, duration)) {
          acquired = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      if (!acquired) throw StateError('동의 이력 저장 중입니다.');
      try {
        await body();
      } finally {
        await store.releaseLease(lease, owner);
      }
    });
    // A completed barrier must not retain an old caller's Zone. Keep only the
    // newest pending operation, so concurrent writes remain ordered and a
    // failed operation still releases the queue for its successor.
    late final Future<void> tail;
    void completed() {
      if (identical(_writes[account], tail)) _writes.remove(account);
    }

    tail = operation.then<void>(
      (_) => completed(),
      onError: (Object _, StackTrace _) => completed(),
    );
    _writes[account] = tail;
    return operation;
  }

  Future<void> event(
    String account,
    String result,
    String source, {
    Map<String, Object?>? status,
    String? grant,
    SharingWorkAdmission? admission,
    bool localRevoke = false,
  }) async {
    if (result == 'unknown') return;
    final isStatus = const {
      'server-status',
      'background-status',
    }.contains(source);
    final statusAdmission = isStatus && result == 'ok'
        ? admission ?? await SharingWorkAdmission.read(store, foreground: true)
        : admission;
    if (isStatus && result == 'ok' && statusAdmission == null) return;
    Future<bool> record({required bool write}) async {
      final previous = await latest(account) ?? <String, Object?>{};
      final currentGrant = status != null
          ? grant
          : grant ?? previous['grant_id'] as String?;
      final sticky =
          localRevoke ||
          (previous['local_revoke'] == true &&
              (currentGrant == null || currentGrant == previous['grant_id']));
      final contributor = status?['contributor'];
      // Consent and suspension are independent. Only an explicit server status
      // declaring this contributor active can clear a recorded suspension.
      final suspended =
          result == 'suspended' ||
          result == 'contributor_suspended' ||
          (previous['suspended'] == true &&
              !(contributor is Map && contributor['status'] == 'active'));
      final effective = suspended
          ? 'suspended'
          : (sticky && result == 'ok' ? 'consent_required' : result);
      final consent = status?['consent'];
      final consentState = localRevoke
          ? 'revoked'
          : (consent is Map ? consent['state'] : previous['consent_state']);
      final isConsentTransition =
          result == 'ok' &&
          currentGrant != null &&
          !sticky &&
          !suspended &&
          (previous['accepted_explicitly'] == true ||
              (previous['consent_state'] != null &&
                  (previous['consent_state'] != 'active' ||
                      previous['grant_id'] != currentGrant)));
      final catchupGrant = isConsentTransition
          ? currentGrant
          : previous['catchup_grant'];
      // 계보가 바뀐 재동의: 이전에 알던 동의 상태가 active 가 아니었다가 active 로 돌아온 경우(철회를 거쳤다).
      // 같은 계보의 동의문 갱신(active -> active, grant 만 바뀜)은 포함하지 않는다.
      final lineageChanged = isConsentTransition
          ? previous['consent_state'] != null &&
                previous['consent_state'] != 'active' &&
                consentState == 'active'
          : previous['catchup_lineage_changed'] == true;
      if (previous['result'] == effective &&
          previous['grant_id'] == currentGrant &&
          previous['local_revoke'] == sticky &&
          previous['consent_state'] == consentState &&
          previous['suspended'] == suspended &&
          previous['catchup_grant'] == catchupGrant &&
          (previous['catchup_lineage_changed'] == true) == lineageChanged &&
          !(localRevoke &&
              (previous.containsKey('reset_completed_transition_count') ||
                  // Replaying the same server-confirmed reset continues its
                  // cleanup. A new local request needs its own transition.
                  (source != 'remote-reset' && _cleaning(previous))))) {
        return true;
      }
      if (!write) return false;
      final records = (previous['transitions'] as List? ?? []).cast<Object?>();
      records.add({
        'state': effective,
        'consent_state': consentState,
        'source': source,
        'at': isoUtc(DateTime.now()),
        'grant_id': currentGrant,
      });
      final next = <String, Object?>{
        ...previous,
        'result': effective,
        'consent_state': consentState,
        'grant_id': currentGrant,
        'local_revoke': sticky,
        'suspended': suspended,
        'catchup_grant': catchupGrant,
        'catchup_lineage_changed': lineageChanged,
        if (isConsentTransition) 'accepted_explicitly': false,
        'transitions': records,
        'status': ?status,
      };
      if (localRevoke || isConsentTransition) {
        next.remove('reset_completed_transition_count');
      }
      await storage.write(
        key: key(account),
        value: jsonEncode(next),
      );
      return true;
    }

    await _write(account, () async {
      if (statusAdmission == null) {
        await record(write: true);
      } else {
        await store.transaction((tx) async {
          if (await statusAdmission.current(tx)) await record(write: true);
        });
      }
    }, tryStatusRefresh: isStatus ? (_) => record(write: false) : null);
  }

  /// 시험용: 동의 기록 쓰기를 실패시킨다.
  @visibleForTesting
  static bool failAcceptedWritesForTest = false;

  Future<void> acceptedExplicitly(String account) => _write(account, () async {
    if (failAcceptedWritesForTest) {
      throw StateError('consent record write failed');
    }
    final previous = await latest(account) ?? <String, Object?>{};
    previous['local_revoke'] = false;
    previous['accepted_explicitly'] = true;
    previous.remove('reset_completed_transition_count');
    await storage.write(key: key(account), value: jsonEncode(previous));
  });

  Future<void> markG1(
    String account,
    String member,
    String? dataset, {
    String? expectedWorkGeneration,
    String? session,
    DateTime? successfulAt,
    SharingWorkAdmission? admission,
    String? expectedAccessRevision,
    String? expectedNativeRevision,
  }) async {
    final write = admission ?? await SharingWorkAdmission.read(store);
    if (write == null) return;
    Future<bool> apply(Transaction tx, {required bool timestampsOnly}) async {
      if (!await write.current(tx)) return true;
      if (expectedWorkGeneration != null &&
          ((await store.meta('work_generation', tx) ?? '0') !=
                  expectedWorkGeneration ||
              await store.meta('revoke_pending', tx) != null)) {
        return true;
      }
      if (expectedAccessRevision != null &&
          (await store.meta('access_denial_revision_v1', tx) ?? '0') !=
              expectedAccessRevision) {
        return true;
      }
      if (expectedNativeRevision != null) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.reload();
        if ((prefs.getString('community_access_revision_v1') ?? '0') !=
            expectedNativeRevision) {
          return true;
        }
      }
      final raw = await storage.read(key: key(account));
      final previous = raw == null
          ? <String, Object?>{}
          : (jsonDecode(raw) as Map).cast<String, Object?>();
      if (previous['local_revoke'] == true ||
          explicitAccessDenial(previous['result'] as String? ?? '')) {
        return true;
      }
      final before = previous['last_g1'];
      // A missing dataset never erases a known one for the same member.
      final kept = before is Map && before['member'] == member
          ? before['dataset']
          : null;
      final confirmedAt = (successfulAt ?? DateTime.now())
          .toUtc()
          .millisecondsSinceEpoch;
      final lastG1 = {
        'at': confirmedAt,
        'member': member,
        'dataset': dataset ?? kept,
        // Session (connected_at) that confirmed this G1. A caller that cannot read it keeps the
        // same member's earlier value (never erased) so a later reset can tell a new login apart.
        'session':
            session ??
            (before is Map && before['member'] == member
                ? before['session']
                : null),
      };
      if (timestampsOnly &&
          (jsonEncode(previous) != raw ||
              confirmedAt < 0 ||
              previous['last_success_at'] is! int ||
              (previous['last_success_at'] as int) < 0 ||
              before is! Map ||
              before['at'] is! int ||
              (before['at'] as int) < 0 ||
              jsonEncode({...before, 'at': confirmedAt}) !=
                  jsonEncode(lastG1))) {
        return false;
      }
      previous['last_success_at'] = confirmedAt;
      previous['last_g1'] = lastG1;
      await storage.write(key: key(account), value: jsonEncode(previous));
      return true;
    }

    return _write(account, () async {
      await store.transaction((tx) => apply(tx, timestampsOnly: false));
    }, tryStatusRefresh: (tx) => apply(tx, timestampsOnly: true));
  }

  /// A reset consumed the G1 evidence: later revoked/none answers are a plain
  /// consent request (G4), never another reset.
  Future<void> clearG1(String account) async {
    await _consumeG1(account);
  }

  static ({String id, int? count, String? database, ResetSqlProgress? sql})
  _readCleanup(Object? raw, Object? transitions) {
    if (raw is! Map ||
        raw.length != (raw.containsKey('sql_done') ? 4 : 3) ||
        !raw.containsKey('count') ||
        !raw.containsKey('database')) {
      throw const FormatException('sharing_restart_consent_cleanup');
    }
    final id = raw['id'], count = raw['count'], database = raw['database'];
    if (id is! String ||
        !_cleanupIdPattern.hasMatch(id) ||
        (database != null && (database is! String || database.isEmpty)) ||
        (count != null &&
            (count is! int ||
                count < 1 ||
                transitions is! List ||
                count > transitions.length))) {
      throw const FormatException('sharing_restart_consent_cleanup');
    }
    return (
      id: id,
      count: count as int?,
      database: database as String?,
      sql: raw.containsKey('sql_done')
          ? _readSqlProgress(raw['sql_done'])
          : null,
    );
  }

  Future<ResetSqlProgress?> completedResetSql(
    Map<String, Object?> row,
    ConsentResetCleanup cleanup, [
    Transaction? tx,
  ]) async {
    final slot = cleanup.keepSession ? _keepSessionCleanup : _endSessionCleanup;
    final saved = _readCleanup(row[slot], row['transitions']);
    if (saved.sql != null) return saved.sql;
    final raw = await store.meta(_resetSqlReceiptKey(cleanup), tx);
    if (raw == null) return null;
    final receipt = _readSqlReceipt(raw);
    return receipt.id == cleanup.id ? receipt.progress : null;
  }

  static String _resetSqlReceipt(
    ConsentResetCleanup cleanup,
    ResetSqlProgress progress,
  ) => jsonEncode({'id': cleanup.id, 'sql_done': _sqlProgressWire(progress)});

  /// The SQL commit and this receipt are atomic. A process cut before the
  /// secure phase write must still leave proof that SQL has already run.
  Future<void> recordResetSqlCommit(
    Transaction tx,
    ConsentResetCleanup cleanup,
    ResetSqlProgress progress,
  ) => store.setMeta(
    _resetSqlReceiptKey(cleanup),
    _resetSqlReceipt(cleanup, progress),
    tx,
  );

  Future<bool> markResetSqlDone(
    ConsentResetCleanup cleanup,
    ResetSqlProgress progress,
  ) async {
    var current = false;
    await _write(cleanup.account, () async {
      final row = await readResetCleanup(cleanup);
      if (row == null || cleanup.database != await store.meta('db_incarnation')) {
        return;
      }
      final slot = cleanup.keepSession
          ? _keepSessionCleanup
          : _endSessionCleanup;
      final saved = row[slot] as Map;
      if (!saved.containsKey('sql_done')) {
        saved['sql_done'] = _sqlProgressWire(progress);
        await storage.write(key: key(cleanup.account), value: jsonEncode(row));
      }
      await store.db.delete(
        'meta',
        where: 'key = ? AND value = ?',
        whereArgs: [
          _resetSqlReceiptKey(cleanup),
          _resetSqlReceipt(cleanup, progress),
        ],
      );
      current = true;
    });
    return current;
  }

  static bool resetWasSupersededByConsent(
    ConsentResetCleanup cleanup,
    Map<String, Object?> row,
  ) {
    if (row['local_revoke'] == false) return true;
    final count = cleanup.transitionCount;
    final transitions = row['transitions'];
    if (count == null || transitions is! List) return false;
    final original = transitions[count - 1];
    final grant = original is Map ? original['grant_id'] : null;
    return transitions
        .skip(count)
        .any(
          (entry) =>
              entry is Map &&
              (entry['state'] == 'ok' ||
                  (entry['consent_state'] == 'active' &&
                      entry['grant_id'] != null &&
                      entry['grant_id'] != grant)),
        );
  }

  static bool _hasLaterLocalRevoke(Map<String, Object?> row, int count) =>
      (row['transitions'] as List)
          .skip(count)
          .any((entry) => entry is Map && entry['source'] == 'local-revoke');

  Future<void> _discardSupersededSlot(
    ConsentResetCleanup cleanup,
    Map<String, Object?> row, {
    bool clearRevokePending = true,
  }) async {
    final key = _resetSqlReceiptKey(cleanup);
    final receipt = await store.meta(key);
    if (receipt != null && _readSqlReceipt(receipt).id == cleanup.id) {
      await store.db.delete(
        'meta',
        where: 'key = ? AND value = ?',
        whereArgs: [key, receipt],
      );
    }
    final count = cleanup.transitionCount;
    if (clearRevokePending &&
        row['local_revoke'] == false &&
        count != null &&
        !_hasLaterLocalRevoke(row, count)) {
      final raw = await store.meta('revoke_pending');
      if (raw != null &&
          (jsonDecode(raw) as Map)['account'] == cleanup.account) {
        await store.db.delete(
          'meta',
          where: 'key = ? AND value = ?',
          whereArgs: ['revoke_pending', raw],
        );
      }
    }
    // Later consent supersedes the old cleanup, but provides no completion
    // proof for a withdrawal at a different transition count.
    row.remove(
      cleanup.keepSession ? _keepSessionCleanup : _endSessionCleanup,
    );
  }

  Future<bool> discardSupersededResetCleanup(
    ConsentResetCleanup cleanup,
  ) async {
    final observed = await readResetCleanup(cleanup);
    if (observed == null || !resetWasSupersededByConsent(cleanup, observed)) {
      return false;
    }
    var discarded = false;
    await _write(cleanup.account, () async {
      final row = await readResetCleanup(cleanup);
      if (row == null ||
          !resetWasSupersededByConsent(cleanup, row) ||
          cleanup.database != await store.meta('db_incarnation')) {
        return;
      }
      await _discardSupersededSlot(cleanup, row);
      await storage.write(
        key: ConsentHistory.key(cleanup.account),
        value: jsonEncode(row),
      );
      discarded = true;
    });
    return discarded;
  }

  /// Capture the operation before SQL, connection and optional session cleanup.
  Future<ConsentResetCleanup?> beginResetCleanup(
    String? account, {
    required bool keepSession,
    Future<void> Function()? beforeSql,
  }) async {
    if (account != null) {
      return _consumeG1(
        account,
        keepSession: keepSession,
        beforeSql: beforeSql,
      );
    }

    // A retry after logout has no session fingerprint. Resume only an
    // unambiguous saved operation, with its original transition count.
    final entries = await storage.readAll();
    if (entries.containsKey(AppPrefsKeys.communitySession)) {
      await beforeSql?.call();
      return null;
    }
    final database = await store.meta('db_incarnation');
    if (database == null) {
      await beforeSql?.call();
      return null;
    }
    ConsentResetCleanup? pending;
    for (final saved in _pendingResetCleanups(
      entries,
      keepSession: keepSession,
    )) {
      if (saved.database != database) continue;
      if (pending != null) {
        await beforeSql?.call();
        return null; // no session to identify which account
      }
      pending = saved;
    }
    final row = pending == null ? null : await readResetCleanup(pending);
    if (row == null || await completedResetSql(row, pending!) == null) {
      await beforeSql?.call();
    }
    return pending;
  }

  static Future<List<ConsentResetCleanup>> pendingResetCleanups({
    FlutterSecureStorage? storage,
  }) async =>
      _pendingResetCleanups(await (storage ?? _defaultStorage).readAll())
          .toList();

  Future<bool> hasCleanupForCurrentWithdrawal(String account) async {
    final row = await latest(account);
    final transitions = row?['transitions'];
    if (row == null || transitions is! List) {
      return false;
    }
    return [_keepSessionCleanup, _endSessionCleanup].any((slot) {
      if (!row.containsKey(slot)) return false;
      final count = _readCleanup(row[slot], transitions).count;
      if (count == null) return false;
      return row['local_revoke'] == false
          ? !_hasLaterLocalRevoke(row, count)
          : row['local_revoke'] == true && count == transitions.length;
    });
  }

  static Iterable<ConsentResetCleanup> _pendingResetCleanups(
    Map<String, String> entries, {
    bool? keepSession,
  }) sync* {
    final prefix = key('');
    for (final entry in entries.entries.where(
      (entry) => entry.key.startsWith(prefix),
    )) {
      final row = jsonDecode(entry.value);
      if (row is! Map) continue;
      for (final slot in [
        if (keepSession != false) _keepSessionCleanup,
        if (keepSession != true) _endSessionCleanup,
      ]) {
        if (!row.containsKey(slot)) continue;
        final saved = _readCleanup(row[slot], row['transitions']);
        yield (
          account: entry.key.substring(prefix.length),
          id: saved.id,
          keepSession: slot == _keepSessionCleanup,
          transitionCount: saved.count,
          database: saved.database,
        );
      }
    }
  }

  Future<Map<String, Object?>?> readResetCleanup(
    ConsentResetCleanup cleanup, {
    Transaction? executor,
  }) async {
    if (executor != null) {
      // A transition writer that already acquired its lease can still be
      // publishing the secure row. Keep the SQL revoke marker in that case.
      final lease = await store.leaseRow(_leaseName(cleanup.account), executor);
      if (lease != null &&
          DateTime.parse(lease['until'] as String).isAfter(DateTime.now())) {
        throw StateError('consent_reset_history_busy');
      }
    }
    final row = await latest(cleanup.account);
    final slot = cleanup.keepSession ? _keepSessionCleanup : _endSessionCleanup;
    if (row == null || !row.containsKey(slot)) return null;
    final saved = _readCleanup(row[slot], row['transitions']);
    return saved.id == cleanup.id &&
            saved.count == cleanup.transitionCount &&
            saved.database == cleanup.database
        ? row
        : null;
  }

  Future<ConsentResetCleanup?> _consumeG1(
    String account, {
    bool? keepSession,
    Future<void> Function()? beforeSql,
  }) async {
    ConsentResetCleanup? cleanup;
    await _write(account, () async {
      final previous = await latest(account);
      if (previous == null) {
        await beforeSql?.call();
        return;
      }
      previous.remove('last_g1');
      previous.remove('last_success_at');
      previous['reset_completed_at'] = DateTime.now().toUtc().toIso8601String();
      final transitions = previous['transitions'];
      final count =
          previous['local_revoke'] == true &&
              transitions is List &&
              transitions.isNotEmpty
          ? transitions.length
          : null;
      previous.remove('reset_completed_transition_count');
      if (keepSession != null) {
        final slot = keepSession ? _keepSessionCleanup : _endSessionCleanup;
        final database = await store.meta('db_incarnation');
        var prior = previous.containsKey(slot)
            ? _readCleanup(previous[slot], transitions)
            : null;
        if (prior != null && prior.database != database) {
          throw StateError('consent_reset_database_changed');
        }
        if (prior != null && database != null) {
          final priorCleanup = (
            account: account,
            id: prior.id,
            keepSession: keepSession,
            transitionCount: prior.count,
            database: prior.database,
          );
          if (resetWasSupersededByConsent(priorCleanup, previous)) {
            await _discardSupersededSlot(
              priorCleanup,
              previous,
              clearRevokePending: false,
            );
            prior = null;
          }
        }
        final otherSlot = keepSession ? _endSessionCleanup : _keepSessionCleanup;
        if (database != null && previous.containsKey(otherSlot)) {
          final other = _readCleanup(previous[otherSlot], transitions);
          if (other.database == database) {
            final otherCleanup = (
              account: account,
              id: other.id,
              keepSession: !keepSession,
              transitionCount: other.count,
              database: other.database,
            );
            if (resetWasSupersededByConsent(otherCleanup, previous)) {
              await _discardSupersededSlot(
                otherCleanup,
                previous,
                clearRevokePending: false,
              );
            }
          }
        }
        // A retry cannot use a newer consent event to settle an older reset.
        final boundCount = prior == null ? count : prior.count;
        final id = prior != null && count == prior.count
            ? prior.id
            : newUuidV4();
        final operation = (
          account: account,
          id: id,
          keepSession: keepSession,
          transitionCount: boundCount,
          database: database,
        );
        if (id != prior?.id ||
            await completedResetSql(previous, operation) == null) {
          await beforeSql?.call();
        }
        if (id != prior?.id) {
          previous[slot] = {
            'id': id,
            'count': boundCount,
            'database': database,
          };
        }
        cleanup = operation;
      } else if (count != null && !_cleaning(previous)) {
        previous['reset_completed_transition_count'] = count;
      }
      await storage.write(key: key(account), value: jsonEncode(previous));
    });
    return cleanup;
  }

  Future<void> finishResetCleanup(
    ConsentResetCleanup cleanup,
  ) => _write(cleanup.account, () async {
    final current = await readResetCleanup(cleanup);
    final slot = cleanup.keepSession ? _keepSessionCleanup : _endSessionCleanup;
    if (current == null ||
        cleanup.database != await store.meta('db_incarnation')) {
      return;
    }
    if (!(current[slot] as Map).containsKey('sql_done')) {
      throw StateError('consent_reset_sql_unconfirmed');
    }
    // Only this invocation (or a retry of its durable ticket) can release it.
    // The other session policy, if in flight, continues to block V4.
    current.remove(slot);
    final transitions = current['transitions'];
    if (current['local_revoke'] == true &&
        transitions is List &&
        transitions.length == cleanup.transitionCount) {
      current['reset_completed_transition_count'] = cleanup.transitionCount;
    }
    await storage.write(key: key(cleanup.account), value: jsonEncode(current));
  });

  /// Migrate only a timestamp actually recorded for a normal server answer.
  /// Missing/seeded/undated history requires a new server check; startup is not
  /// evidence and must never grant another seven days.
  Future<Map<String, Object?>?> seedLastG1(
    String account,
    String member,
    String? dataset,
  ) async {
    Map<String, Object?>? migrated;
    await _write(account, () async {
      final previous = await latest(account);
      if (previous == null ||
          previous['last_g1'] != null ||
          previous['g1_seeded'] == true ||
          previous['reset_completed_at'] != null ||
          previous['result'] != 'ok' ||
          previous['consent_state'] != 'active' ||
          previous['local_revoke'] == true ||
          previous['suspended'] == true) {
        return;
      }
      final status = previous['status'];
      final identity = status is Map ? status['account'] : null;
      final official = status is Map ? status['official_account'] : null;
      if (identity is! Map ||
          identity['fingerprint'] != account ||
          (dataset != null &&
              (official is! Map || official['dataset_key'] != dataset))) {
        return;
      }
      final transitions = previous['transitions'];
      if (transitions is! List) return;
      DateTime? confirmed;
      for (final row in transitions) {
        if (row is Map &&
            row['state'] == 'ok' &&
            const {
              'server-status',
              'background-status',
            }.contains(row['source']) &&
            row['at'] is String) {
          final at = DateTime.tryParse(row['at'] as String);
          if (at != null && !at.isAfter(DateTime.now())) confirmed = at;
        }
      }
      if (confirmed == null) return;
      previous['last_success_at'] = confirmed.millisecondsSinceEpoch;
      previous['last_g1'] = {
        'at': confirmed.millisecondsSinceEpoch,
        'member': member,
        'dataset': dataset,
        'migrated': true,
      };
      migrated = previous;
      await storage.write(key: key(account), value: jsonEncode(previous));
    });
    return migrated;
  }

  static bool graceValid(
    Map<String, Object?>? history,
    String member,
    String? dataset,
    DateTime now,
  ) {
    final verified = history?['last_g1'];
    if (verified is! Map ||
        verified['seeded'] == true ||
        explicitAccessDenial(history?['result'] as String? ?? '') ||
        history?['local_revoke'] == true ||
        history?['consent_state'] != 'active' ||
        history?['suspended'] == true) {
      return false;
    }
    final at = history?['last_success_at'] ?? verified['at'];
    if (at is! num ||
        verified['member'] != member ||
        verified['dataset'] != dataset) {
      return false;
    }
    return offlineGrace(
      at / 1000,
      now.toUtc().millisecondsSinceEpoch / 1000,
      true,
    );
  }

  Future<bool> catchupLineageChanged(String account, String grant) async {
    final state = await latest(account);
    return state?['catchup_grant'] == grant &&
        state?['catchup_lineage_changed'] == true;
  }

  Future<bool> needsCatchup(String account, String grant) async =>
      (await latest(account))?['catchup_grant'] == grant;

  Future<bool> uploadBlocked(String account, String? grant) async {
    final state = await latest(account);
    return state?['local_revoke'] == true &&
        (grant == null || state?['grant_id'] == grant);
  }

  /// Preserve original scope. The snapshot is for local capture only. Uploads
  /// require a fresh server check; a later confirmed grant may reshare SAME
  /// account/dataset records via the durable consent catch-up job.
  Future<void> pauseCapture(
    String account,
    String dataset, {
    bool consentDenied = false,
  }) async {
    final admission = await SharingWorkAdmission.read(store, foreground: true);
    if (admission == null) return;
    final history = await latest(account);
    final ctx = await store.context();
    final same =
        ctx != null &&
        ctx['contributor_fingerprint'] == account &&
        ctx['dataset_key'] == dataset &&
        ctx['consent_grant_id'] != null;
    final lastAllows =
        history?['result'] == 'ok' ||
        (history == null &&
            same &&
            (ctx['state'] == 'active' ||
                ctx['inactive_reason'] == 'cloud_unavailable'));
    final transferable =
        same &&
        lastAllows &&
        !consentDenied &&
        !await uploadBlocked(account, ctx['consent_grant_id']?.toString());
    final datasetId = await store.localDatasetId();
    await store.transaction((tx) async {
      if (!await admission.current(tx)) return;
      await store.setMeta(
        'offline_capture',
        jsonEncode({
          'account': account,
          'dataset_key': dataset,
          'local_dataset_id': datasetId,
          'context': transferable ? ctx : null,
          'blocked_reason': transferable
              ? null
              : (consentDenied ? 'consent_denied' : 'consent_unknown'),
        }),
        tx,
      );
    });
  }

  Future<void> clearCapture({SharingWorkAdmission? admission}) async {
    final write =
        admission ?? await SharingWorkAdmission.read(store, foreground: true);
    if (write == null) return;
    await store.transaction((tx) async {
      if (!await write.current(tx)) return;
      await tx.delete('meta', where: 'key=?', whereArgs: ['offline_capture']);
    });
  }
}
