import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import '../community/attestation/session_contract.dart';
import '../community/auth/auth_commit_fence.dart';
import '../community/auth/shared_scope_assessment.dart'
    show isPreparationSupersededByCompletedOfficialScope;
import '../community/campaign/control/legacy_producer_inventory.dart';
import '../community/capture/capture_retry_store.dart';
import '../community/capture/raw_ingest.dart' show rawEventContentProjection;
import '../community/client_notice.dart';
import '../community/community_store.dart'
    show CommunityCreationReceipt, communityStoreSchemaVersion, contextFields;
import '../community/consent_history.dart';
import '../community/raw_backfill_unstick.dart'
    show rawBackfillUnstickKey, rawBackfillUnstickVersion;
import '../community/diagnostics/diagnostics_delivery.dart';
import '../community/gate/access_evidence.dart' show explicitAccessDenial;
import '../community/ownership/common_status.dart';
import '../community/report/report_env.dart' show ReportEnv;
import '../community/sharing/first_share_confirmation.dart';
import '../community/sharing/sharing_status.dart'
    show LocalCaptureOrigin, LocalCaptureOriginKind, validCaptureOriginUtc;
import '../community/upload/share_full_sync_job.dart';
import '../community/upload/share_job_progress.dart';
import '../community/upload/share_upload_service.dart';
import '../community/upload/upload_policy.dart';
import '../community/v3/normal_observation.dart';
import '../community/v3/wire.dart' show v3Hash;
import '../community/v3/legacy_outbox.dart';
import '../community/v3/metadata.dart';
import '../community/v3/persistence.dart';
import '../community/v3/recovery_frozen_snapshot.dart';
import 'community_auth_service.dart';

part 'shared_history_stored_values.dart';

enum SharedUploadObligations { idle, outstanding, unknown }

typedef SharedHistoryRestartEvidence = ({
  SharedUploadObligations obligations,
  bool unlinkNoticePending,
});

/// OWNER가 복사한 개인 읽기 전용 `community.db` 스냅샷을 community fence 없이 연다.
/// 원본 공유 DB의 `DatabaseStorage._requireCommunityOpenAllowed` 검사는 그대로 유지된다.
Future<Database> openSharedHistorySnapshotReadOnly(String snapshotPath) =>
    openReadOnlyDatabase(snapshotPath, singleInstance: false);

Future<SharedUploadObligations> readSharedUploadObligations(
  String? snapshotPath,
  FlutterSecureStorage secure, {
  String? captureRetryPath,
  SharedPreferences? prefs,
}) async => (await readSharedHistoryRestartEvidence(
  snapshotPath,
  secure,
  captureRetryPath: captureRetryPath,
  prefs: prefs,
)).obligations;

/// Reads only the OWNER's verified private copy and the original secure slots.
/// This is independent of the older restart's communityRows reply.
Future<SharedHistoryRestartEvidence> readSharedHistoryRestartEvidence(
  String? snapshotPath,
  FlutterSecureStorage secure, {
  String? captureRetryPath,
  SharedPreferences? prefs,
}) async {
  const unreadable = (
    obligations: SharedUploadObligations.unknown,
    unlinkNoticePending: false,
  );
  try {
    final pendingHealth = prefs == null
        ? const <String, String>{}
        : await _readPendingHealth(prefs);
    final before = await secure.readAll();
    final secureSlots = await readRecoveryFrozenSecureReadSet(storage: secure);
    if (!secureSlots.matchesInventory(before)) {
      return unreadable;
    }
    final probe = before[CommunityAuthService.kakaoUnlinkProbeKey];
    if (probe != null && probe.length > 1024 * 1024) return unreadable;
    final unlinkStage = probe == null
        ? null
        : KakaoUnlinkProbe.readStoredStage(probe);
    final secureResult = _secureObligations(before, unlinkStage);
    final SharedUploadObligations sqlResult;
    if (snapshotPath == null) {
      sqlResult = SharedUploadObligations.idle;
    } else {
      final db = await openSharedHistorySnapshotReadOnly(snapshotPath);
      try {
        sqlResult = await db.transaction(
          (tx) => _Snapshot(tx, secureSlots).read(),
          exclusive: false,
        );
      } finally {
        await db.close();
      }
    }
    final after = await secure.readAll();
    if (!_sameInventory(before, after) ||
        (prefs != null &&
            !_sameInventory(pendingHealth, await _readPendingHealth(prefs)))) {
      return unreadable;
    }
    final capture =
        captureRetryPath == null ||
            (await CaptureRetryStore.captureRetryIds(
              File(captureRetryPath),
            )).isEmpty
        ? SharedUploadObligations.idle
        : SharedUploadObligations.outstanding;
    final diagnostics = pendingHealth.isEmpty
        ? SharedUploadObligations.idle
        : SharedUploadObligations.outstanding;
    return (
      obligations: _combine(
        diagnostics,
        _combine(capture, _combine(secureResult, sqlResult)),
      ),
      unlinkNoticePending:
          !before.containsKey(CommunityAuthService.sessionKey) &&
          unlinkStage == KakaoUnlinkStage.notice,
    );
  } on Exception {
    return unreadable;
  } on TypeError {
    return unreadable;
  }
}

bool _sameInventory(Map<String, Object?> before, Map<String, Object?> after) =>
    before.length == after.length &&
    before.entries.every((entry) => after[entry.key] == entry.value);

Future<Map<String, String>> _readPendingHealth(SharedPreferences prefs) async {
  await prefs.reload();
  final pending = <String, String>{};
  for (final key in prefs.getKeys()) {
    if (!key.startsWith(diagnosticsHealthPendingPrefix)) continue;
    final owner = key.substring(diagnosticsHealthPendingPrefix.length);
    final raw = prefs.get(diagnosticsHealthPendingKey(owner));
    if (raw is! String || raw.length > 1024 * 1024) {
      throw const FormatException('shared_history_diagnostics');
    }
    parsePendingDiagnosticsHealth(raw, owner);
    pending[key] = raw;
  }
  return pending;
}

SharedUploadObligations _combine(
  SharedUploadObligations first,
  SharedUploadObligations second,
) {
  if (first == SharedUploadObligations.unknown ||
      second == SharedUploadObligations.unknown) {
    return SharedUploadObligations.unknown;
  }
  if (first == SharedUploadObligations.outstanding ||
      second == SharedUploadObligations.outstanding) {
    return SharedUploadObligations.outstanding;
  }
  return SharedUploadObligations.idle;
}

Map<String, Object?> _object(Object? text) {
  if (text is! String || text.isEmpty) {
    throw const FormatException('shared_history_value');
  }
  final decoded = jsonDecode(text);
  if (decoded is! Map<String, Object?>) {
    throw const FormatException('shared_history_object');
  }
  return decoded;
}

bool _text(Object? value) => value is String && value.isNotEmpty;
bool _finishedTime(Object? value) =>
    value is String && DateTime.tryParse(value) != null;
final _digest = RegExp(r'^[0-9a-f]{64}$');
final _keyPrefix = RegExp(r'^[0-9a-f]{24}$');
final _project = RegExp(r'^[0-9a-f]{16}$');
final _fingerprint = RegExp(r'^[0-9a-f]{32}$');
final _connectionId = RegExp(r'^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$');
final _resendVersion = RegExp(
  r'^\d{4}-\d{2}-\d{2}\.\d+\|mobile-parser-\d+(?:\|v3:[0-9a-f]{64})?$',
);
final _catchupPassId = RegExp(r'^[0-9a-f]{32}#[1-9][0-9]*$');
final _catchupMarkerRevision = RegExp(r'^rr[1-9][0-9]*$');
final _catchupSourceReport = RegExp(r'^[0-9A-Za-z_-]{1,40}$');

// v2.7.5 `ccm:<passId>:<sourceReportId>:<payloadSha256|rr<revision>>` 중복 방지
// 마커. 실제 미전송 이벤트는 source_journal/outbox/v3_source_queue 가 추적한다.
void _readCatchupMarker(String key, String value) {
  final parts = key.split(':');
  if (parts.length != 4 ||
      parts[0] != 'ccm' ||
      !_catchupPassId.hasMatch(parts[1]) ||
      !_catchupSourceReport.hasMatch(parts[2]) ||
      !(_digest.hasMatch(parts[3]) ||
          _catchupMarkerRevision.hasMatch(parts[3])) ||
      !_connectionId.hasMatch(value)) {
    throw const FormatException('shared_history_catchup_marker');
  }
}

SharedUploadObligations _secureObligations(
  Map<String, String> secure,
  KakaoUnlinkStage? unlinkStage,
) {
  var result = SharedUploadObligations.idle;
  for (final entry in secure.entries) {
    final key = entry.key;
    if (!key.startsWith('community_')) continue;
    if (entry.value.length > 1024 * 1024) {
      return SharedUploadObligations.unknown;
    }
    switch (key) {
      case v3PendingStorageKey:
      case v3UploadSessionStorageKey:
        final slot = _secureSlot(entry.value);
        if (key == v3UploadSessionStorageKey) {
          _requireStored(_digest.hasMatch(slot.scope), 'upload_session_scope');
          _readStoredUploadSession(slot.value);
        } else {
          _requireStored(_digest.hasMatch(slot.scope), 'attestation_scope');
          _readAttestationPending(slot.value);
          result = SharedUploadObligations.outstanding;
        }
      case CommunityAuthService.pendingLoginKey:
        CommunityAuthService.validateStoredPendingLogin(entry.value);
        result = SharedUploadObligations.outstanding;
      case CommunityAuthService.sessionKey:
        if (CommunityAuthService.storedSessionNeedsReauthentication(entry.value)) {
          result = SharedUploadObligations.outstanding;
        }
      case 'community_connection_v1':
        final connection = CommunityAuthService.parseStoredConnection(entry.value);
        if (connection == null ||
            connection['v'] is! int ||
            !_connectionId.hasMatch(connection['connection_id'] as String) ||
            !_digest.hasMatch(connection['dataset_key'] as String) ||
            !_project.hasMatch(connection['project_namespace'] as String) ||
            (connection['writer_epoch'] as int) <= 0) {
          return SharedUploadObligations.unknown;
        }
      case CommunityAuthService.consumedCallbackKey:
        if (!CommunityAuthService.isConsumedCallbackFingerprint(entry.value)) {
          return SharedUploadObligations.unknown;
        }
      case CommunityAuthService.kakaoUnlinkProbeKey:
        if (unlinkStage != KakaoUnlinkStage.notice) {
          result = SharedUploadObligations.outstanding;
        }
      default:
        if (key.startsWith('community_consent_history_v1:')) {
          _requireStored(
            key.length > 'community_consent_history_v1:'.length,
            'consent_key',
          );
          if (ConsentHistory.storedWithdrawalPending(entry.value)) {
            result = SharedUploadObligations.outstanding;
          }
        } else if (key.startsWith('community_v3_session_wait_')) {
          if (_readSessionWait(key, entry.value)) {
            result = SharedUploadObligations.outstanding;
          }
        } else if (key.startsWith('community_v3_session_rejected_')) {
          _readSessionRejection(key, entry.value);
          result = SharedUploadObligations.outstanding;
        } else {
          return SharedUploadObligations.unknown;
        }
    }
  }
  return result;
}

class _Snapshot {
  _Snapshot(this.db, this.secure);
  final Transaction db;
  final RecoveryFrozenSecureReadSet secure;
  final _budget = Stopwatch()..start();
  static const _rowLimit = 32000;
  // SQLite stores Android's CREATE TABLE IF NOT EXISTS without the modifier.
  static final _androidMetadataSchema = RegExp(
    r'^CREATE\s+TABLE\s+android_metadata\s*\(\s*locale\s+TEXT\s*\)$',
    caseSensitive: false,
  );
  static const _baseTables = {
    'meta',
    'context',
    'outbox',
    'source_journal',
    'upload_runs',
    'schedule_runs',
    'leases',
    'rebuild_jobs',
    'rebuild_items',
    'report_latest',
    'report_latest_staging',
    'detail_status',
    'server_completed',
  };
  static const _lazyTables = {
    'auth_authority',
    'auth_transition_preparation',
    'v3_client_state',
    'v3_source_queue',
    'v3_source_cursor',
    'legacy_outbox_disposition',
    'legacy_outbox_handoff',
    'legacy_outbox_history',
    'legacy_outbox_resolution',
    'legacy_outbox_scan',
    'legacy_outbox_deferred_scan',
    'legacy_outbox_handoff_items',
    'raw_backfill_items',
    'raw_backfill_supplements',
    'raw_body_blobs',
  };

  var _result = SharedUploadObligations.idle;
  late final Set<String> _tables;
  late final Map<String, String> _meta;
  late final Set<String> _datasets;
  final _transportAccounts = <String>{};
  final _settledJournal = <String, List<Map<String, Object?>>>{};
  final _terminalEvents = <(String, String)>{};
  final _closedJournal = <String>{};
  final _rawStoredJournal = <String>{};
  final _rebuilds =
      <String, ({Object? dataset, Object? state, Object? gapsAcceptedAt, bool finished})>{};
  final _rebuildFailures = <String, Set<String>>{};

  Future<SharedUploadObligations> read() async {
    _tables = {
      for (final row in await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
      ))
        row['name'] as String,
    };
    if (!_tables.containsAll(_baseTables) ||
        (await db.rawQuery(
          'SELECT 1 FROM pragma_foreign_key_check LIMIT 1',
        )).isNotEmpty) {
      return SharedUploadObligations.unknown;
    }
    _meta = {
      for (final row in await _rows('meta', ['key', 'value']))
        _requiredText(row['key']): row['value'] as String,
    };
    _datasets = _readDatasetLineage(_meta);
    final version = int.tryParse(_meta['schema_version'] ?? '');
    if (version == null ||
        version < 1 ||
        version > communityStoreSchemaVersion ||
        (version >= 2 && !_tables.contains('upload_control'))) {
      return SharedUploadObligations.unknown;
    }
    for (final table in _tables.difference({
      ..._baseTables,
      ..._lazyTables,
      'upload_control',
    })) {
      if (table == 'android_metadata') {
        final definition = await db.rawQuery(
          "SELECT sql FROM sqlite_master WHERE type='table' AND name=?",
          [table],
        );
        if (!_androidMetadataSchema.hasMatch(
              definition.single['sql'] as String,
            ) ||
            (await db.rawQuery(
                  'SELECT 1 FROM android_metadata LIMIT 2',
                )).length >
                1) {
          return SharedUploadObligations.unknown;
        }
      } else if (!RegExp(r'^[a-zA-Z0-9_]+$').hasMatch(table) ||
          (await db.rawQuery('SELECT 1 FROM "$table" LIMIT 1')).isNotEmpty) {
        return SharedUploadObligations.unknown;
      }
    }
    final authority = AuthCommitFence.authorityFromRows(
      tablePresent: _tables.contains('auth_authority'),
      rows: await _rows('auth_authority', null),
    );
    final database = _meta['db_incarnation'];
    if (authority != null && authority.dbUuid != database) {
      throw const FormatException('shared_history_auth_database');
    }
    final prepRows = await _rows('auth_transition_preparation', null);
    if (authority?.phase == AuthPhase.transitioning ||
        authority?.phase == AuthPhase.reauthRequired ||
        (prepRows.isNotEmpty &&
            !_isSettledPreparationReceipt(authority, prepRows))) {
      _outstanding();
    }
    if (authority?.ownerId case final owner?) _transportAccounts.add(owner);
    await _readManifest();
    await _readUploadControl();
    await _transport();
    await _journalAndRuns();
    await _jobs();
    final owner = authority?.ownerId;
    final ownershipKeys =
        database != null && owner != null && authority?.dbUuid == database
        ? initialOwnershipCacheKeys(_meta, database, owner)
        : const <String>{};
    await _backfill(ownershipKeys);
    _checkBudget();
    return _result;
  }

  Future<void> _readManifest() async {
    final scope = _meta['manifest_scope'];
    String? manifestDataset;
    if (scope != null) {
      final parts = scope.split(':');
      final epoch = parts.length == 2 ? int.tryParse(parts[1]) : null;
      if (epoch == null || epoch <= 0 || parts[1] != '$epoch' ||
          !_digest.hasMatch(parts[0])) {
        throw const FormatException('shared_history_manifest_scope');
      }
      manifestDataset = parts[0];
      for (final row in await _rows('context', ['state', 'dataset_key', 'writer_epoch'])) {
        if (row['state'] == 'active' &&
            (row['dataset_key'] != parts[0] || row['writer_epoch'] != epoch)) {
          throw const FormatException('shared_history_manifest_context');
        }
      }
    }
    String? manifestTime;
    for (final row in await _rows('server_completed', ['dataset_key','key_prefix','fetched_at'])) {
      if (!_digest.hasMatch(_requiredText(row['dataset_key'])) ||
          !_keyPrefix.hasMatch(_requiredText(row['key_prefix'])) ||
          !_finishedTime(row['fetched_at'])) {
        throw const FormatException('shared_history_manifest_row');
      }
      if (scope != null && row['dataset_key'] == manifestDataset) {
        final at = row['fetched_at'] as String;
        if (manifestTime != null && at != manifestTime) {
          throw const FormatException('shared_history_manifest_batch');
        }
        manifestTime = at;
      }
    }
  }

  Future<void> _readUploadControl() async {
    for (final row in await _rows('upload_control', [
      'scope', 'state', 'next_attempt_at', 'consecutive_failures',
      'last_error_code', 'updated_at',
    ])) {
      _requiredText(row['scope']);
      final failures = row['consecutive_failures'];
      final error = row['last_error_code'];
      final next = row['next_attempt_at'];
      if (!_finishedTime(row['updated_at']) ||
          failures is! int || failures < 0 ||
          (error != null && !_text(error))) {
        throw const FormatException('shared_history_upload_control');
      }
      switch (row['state']) {
        case 'ready' when failures == 0 && next == null && error == null:
          break;
        // Cooling down is history. The outbox, runs and share job readers
        // below separately require that every follow-up obligation is settled.
        case 'cooling_down' when failures > 0 && _finishedTime(next):
          break;
        case 'probing' when failures > 0 && _finishedTime(next):
          _outstanding();
        default:
          throw const FormatException('shared_history_upload_control_state');
      }
    }
  }

  void _checkBudget() {
    if (_budget.elapsed > const Duration(seconds: 8)) {
      throw const FormatException('shared_history_read_limit');
    }
  }

  Future<List<Map<String, Object?>>> _rows(
    String table,
    List<String>? columns,
  ) async {
    _checkBudget();
    if (!_tables.contains(table)) return const [];
    final count =
        (await db.rawQuery('SELECT COUNT(*) n FROM $table')).single['n'] as int;
    if (count > _rowLimit) {
      throw const FormatException('shared_history_row_limit');
    }
    final rows = <Map<String, Object?>>[];
    for (var offset = 0; offset < count; offset += 128) {
      _checkBudget();
      rows.addAll(
        await db.query(table, columns: columns, limit: 128, offset: offset),
      );
    }
    if (rows.length != count) {
      throw const FormatException('shared_history_row_count');
    }
    if (columns != null) {
      final actual = (await db.rawQuery(
        'PRAGMA table_info($table)',
      )).map((row) => row['name']);
      if (!columns.every(actual.contains)) {
        throw const FormatException('shared_history_columns');
      }
    }
    return rows;
  }

  void _outstanding() => _result = SharedUploadObligations.outstanding;

  /// Matches the completed transition receipt written by
  /// `auth_session_transitions.dart:126-133` (`auth_transition.dart:787-790`)
  /// and verified in `legacy_reconfirmation_intake.dart:685-715` and
  /// `shared_scope_assessment.dart:688-700,822-826`, including login receipts
  /// superseded by a completed `officialScope` transition for the same login.
  static bool _isSettledPreparationReceipt(
    AuthAuthoritySnapshot? authority,
    List<Map<String, Object?>> prepRows,
  ) {
    if (authority == null) return false;
    if (authority.phase != AuthPhase.stable &&
        authority.phase != AuthPhase.loggedOut) {
      return false;
    }
    if (authority.pendingOpId != null) return false;
    if (prepRows.length != 1) return false;
    final prep = prepRows.single;
    if (prep['id'] != 1 || prep['producer_version'] != 1) return false;
    if (prep['db_incarnation'] != authority.dbUuid) return false;
    final lastGen = authority.row['last_completed_generation'];
    if (lastGen is! int || lastGen < 1 || lastGen != authority.generation) {
      return false;
    }
    final prepGen = prep['auth_generation'];
    if (prepGen is! int || prepGen < 1) return false;
    final lastOp = authority.row['last_completed_op_id'];
    final prepOp = prep['operation_id'];
    if (!_text(lastOp) || !_text(prepOp)) return false;
    final lastDesc = authority.row['last_completed_descriptor'];
    final prepDesc = prep['descriptor'];
    if (!_text(lastDesc) || !_text(prepDesc)) return false;
    if (prepGen == lastGen && prepOp == lastOp && prepDesc == lastDesc) {
      return true;
    }
    return authority.phase == AuthPhase.stable &&
        isPreparationSupersededByCompletedOfficialScope(authority, prep);
  }

  String _requiredText(Object? value) {
    if (value is! String || value.isEmpty) {
      throw const FormatException('shared_history_required_value');
    }
    return value;
  }

  bool _validRawJournalEvidence(Object? rawText) {
    if (rawText is! String || rawText.isEmpty) return false;
    final Object? decoded;
    try {
      decoded = jsonDecode(rawText);
    } on FormatException {
      return false;
    }
    if (decoded is! Map || decoded['raw'] is! Map) return false;
    final content = rawEventContentProjection(decoded);
    final rawHash = (content['raw'] as Map)['sha256'];
    if (!_matches(_digest, rawHash)) return false;
    final supplement = content['supplement_sha256'];
    final observation = content['client_observation_sha256'];
    return (supplement == null || _matches(_digest, supplement)) &&
        (observation == null || _matches(_digest, observation));
  }

  Future<void> _journalAndRuns() async {
    final journal = <String, bool>{};
    final nextRevision = int.tryParse(_meta['next_revision'] ?? '');
    final hasRawColumn = _tables.contains('source_journal') &&
        (await db.rawQuery('PRAGMA table_info(source_journal)'))
            .any((row) => row['name'] == 'raw_event_json');
    for (final row in await _rows('source_journal', [
      'event_id',
      'source_revision',
      'personal_save_state',
      'eligible',
      'ack_status',
      'acked_at',
      'receipt_id',
      'projection_status',
      'blocked_reason',
      'dataset_key',
      'contributor_fingerprint',
      'connection_id',
      'consent_grant_id',
      'writer_epoch',
      if (hasRawColumn) 'raw_event_json',
    ])) {
      final id = _requiredText(row['event_id']);
      final save = row['personal_save_state'];
      final eligible = row['eligible'];
      final revision = row['source_revision'];
      if (revision is! int || revision <= 0 ||
          nextRevision == null || revision >= nextRevision) {
        throw const FormatException('shared_history_journal_revision');
      }
      if (!const {'saved', 'pending', 'failed'}.contains(save) ||
          (eligible != 0 && eligible != 1)) {
        throw const FormatException('shared_history_journal');
      }
      var settled = false;
      if (row['ack_status'] != null) {
        HistoricalUploadAckProjection.fromJournal(row);
        settled =
            _finishedTime(row['acked_at']) &&
            const {
              'published',
              'stale_ignored',
              'quarantined',
            }.contains(row['projection_status']);
      }
      // D528·D542(이슈 156): 완료/비완료(eligible)를 가리지 않고, 정산 증거가 없는
      // journal 행은 모두 미정산 업로드 의무다. 비완료 백업 행도 같은 규칙으로 본다.
      if (!settled) {
        // A V3 proof can settle a journal event even when its old ACK column is empty.
        final valid = _hasJournalCompletion(id, row);
        if (!valid) _outstanding();
        settled = valid;
      }
      if (journal.containsKey(id)) {
        throw const FormatException('shared_history_event');
      }
      journal[id] = settled;
      if (settled) {
        _closedJournal.add(id);
        if (hasRawColumn &&
            const {'stored', 'no_change', 'duplicate'}
                .contains(row['ack_status']) &&
            _validRawJournalEvidence(row['raw_event_json'])) {
          _rawStoredJournal.add(id);
        }
      }
    }
    for (final row in await _rows('outbox', ['event_id', 'state'])) {
      final id = _requiredText(row['event_id']);
      if (!journal.containsKey(id)) {
        throw const FormatException('shared_history_outbox_origin');
      }
      switch (row['state']) {
        case 'pending' || 'in_flight' || 'retry_wait' || 'auth_required':
          _outstanding();
        case 'blocked' || 'dead_letter':
          if (journal[id] != true) _outstanding();
        default:
          throw const FormatException('shared_history_outbox_state');
      }
    }
    for (final row in await _rows('upload_runs', ['result', 'finished_at'])) {
      final result = row['result'];
      final finished = row['finished_at'];
      if (!const {
            'running',
            'no_change',
            'success',
            'partial',
            'auth_required',
            'consent_required',
            'connection_required',
            'offline',
            'failed',
            'deferred',
            'sent',
            'no_pending',
            'not_due',
            'cooldown',
            'busy_other_run',
            'needs_auth',
            'needs_consent',
            'blocked_gate',
            'more_pending',
            'writer_superseded',
          }.contains(result) ||
          (finished != null && !_finishedTime(finished)) ||
          (result == 'running' && finished != null)) {
        throw const FormatException('shared_history_run_state');
      }
      if (finished == null) _outstanding();
    }
    for (final row in await _rows('schedule_runs', ['state', 'finished_at'])) {
      switch (row['state']) {
        case 'due' || 'running' || 'deferred':
          _outstanding();
        case 'succeeded' || 'failed':
          if (!_finishedTime(row['finished_at'])) _outstanding();
        default:
          throw const FormatException('shared_history_schedule_state');
      }
    }
    for (final row in await _rows('leases', ['name', 'owner', 'until'])) {
      _requiredText(row['name']);
      _requiredText(row['owner']);
      if (!_finishedTime(row['until'])) {
        throw const FormatException('shared_history_lease');
      }
      _outstanding();
    }
    for (final row in await _rows('rebuild_jobs', [
      'run_id',
      'local_dataset_id',
      'state',
      'completed_at',
      'gaps_accepted_at',
    ])) {
      final id = _requiredText(row['run_id']);
      final finished = const {'completed', 'completed_with_gaps', 'abandoned'}
              .contains(row['state']) &&
          _finishedTime(row['completed_at']);
      _rebuilds[id] = (
        dataset: row['local_dataset_id'],
        state: row['state'],
        gapsAcceptedAt: row['gaps_accepted_at'],
        finished: finished,
      );
      if (!finished) _outstanding();
    }
    for (final row in await _rows('rebuild_items', ['run_id', 'source_report_id', 'state'])) {
      final run = _requiredText(row['run_id']);
      final job = _rebuilds[run];
      if (job == null) {
        throw const FormatException('shared_history_rebuild_orphan');
      }
      if (!job.finished ||
          !const {'fetched', 'failed_permanent'}.contains(row['state'])) {
        _outstanding();
      }
      if (row['state'] == 'failed_permanent') {
        (_rebuildFailures[run] ??= {}).add(_requiredText(row['source_report_id']));
      }
    }
    for (final entry in _rebuilds.entries) {
      final run = entry.key, job = entry.value;
      if (!job.finished) continue;
      final failures = _rebuildFailures[run] ?? const <String>{};
      if (job.state == 'completed_with_gaps') {
        if (!_finishedTime(job.gapsAcceptedAt) ||
            failures.isEmpty ||
            !_meta.containsKey('rebuild_offered_gaps:$run')) {
          throw const FormatException('shared_history_rebuild_gaps_acceptance');
        }
      } else if (job.state == 'completed') {
        if (job.gapsAcceptedAt != null || failures.isNotEmpty) {
          throw const FormatException('shared_history_rebuild_gaps_acceptance');
        }
      }
    }
    if ((await _rows('report_latest_staging', [
      'run_id',
      'event_id',
    ])).isNotEmpty) {
      _outstanding();
    }
  }

  void _readV3Status(String owner, String raw) {
    final row = _object(raw);
    final context = row['context'];
    final counts = row['counts'];
    if (!_keys(row, {'context', 'counts', 'acked_at', 'next_retry_at'}) ||
        !_fingerprint.hasMatch(owner) ||
        context is! Map ||
        context['contributor_fingerprint'] != owner ||
        !_captureBinding(context, full: false) ||
        counts is! Map ||
        !_keys(counts, {'acked', 'published', 'waiting', 'blocked', 'not_public'}, {
          'sent', 'superseded', 'quarantined', 'schema_rejected',
          'ownership_blocked', 'ownership_excluded', 'ownership_excluded_local',
          'ownership_snapshot_pending', 'ownership_unconfirmed',
          'yielded_for_fresh_status',
        }) ||
        counts.values.any((value) => value is! int || value < 0) ||
        ((counts['waiting'] as int) > 0) != (row['next_retry_at'] != null) ||
        ['acked_at', 'next_retry_at'].any(
          (key) => row[key] != null && !validCaptureOriginUtc(row[key]),
        )) {
      throw const FormatException('shared_history_v3_status');
    }
    // These counts are telemetry. Actual queued receipts and uploads were
    // checked independently, even if this cache still says they were waiting.
  }

  bool _hasJournalCompletion(String journalId, Map<String, Object?> row) =>
      _settledJournal[journalId]?.any((tracking) {
        final account = tracking['account_id'];
        final binding = tracking['binding'];
        return account is String &&
            binding is Map &&
            normalContributor(account) == row['contributor_fingerprint'] &&
            tracking['dataset_key'] == row['dataset_key'] &&
            sameNormalBinding(binding, row);
      }) ??
      false;

  Future<void> _jobs() async {
    const prefix = 'share_full_sync:v1:';
    final checkpoints = <String>{};
    for (final entry in _meta.entries.where((e) => e.key.startsWith(prefix))) {
      final address = entry.key.substring(prefix.length);
      final ref = address.split(':').first;
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(ref)) {
        throw const FormatException('shared_history_job_scope');
      }
      if (address != ref) {
        if (!address.startsWith('$ref:collected:') ||
            address.length <= ref.length + 11) {
          throw const FormatException('shared_history_job_key');
        }
        _readCollectionCheckpoint(
          address.substring(ref.length + ':collected:'.length),
          entry.value,
        );
        checkpoints.add(ref);
        continue;
      }
      final job = _object(entry.value);
      if (!_keys(job, {
            'scope', 'generation', 'paused', 'collection_complete', 'phase',
            'updated_at',
          }, {'created_reason', 'next_retry_ms', 'token', 'wait_reason'}) ||
          !_validJobDetails(job) ||
          job['scope'] != ref ||
          job['generation'] is! int ||
          (job['generation'] as int) < 0 ||
          job['paused'] is! bool ||
          job['collection_complete'] is! bool ||
          !validCaptureOriginUtc(job['updated_at']) ||
          !const {
            'queued',
            'collecting',
            'waiting',
            'paused',
            'confirming',
            'complete',
          }.contains(job['phase'])) {
        throw const FormatException('shared_history_job');
      }
      if (job['collection_complete'] != true || job['paused'] == true) {
        _outstanding();
        continue;
      }
      final scope = await _jobScope(ref);
      if (scope == null) {
        throw const FormatException('shared_history_job_identity');
      }
      final persisted = await ShareFullSyncJobs(
        db: db,
        write: <T>(Future<T> Function(Transaction) _) async =>
            throw StateError('read_only'),
      ).read(scope);
      if (persisted == null) {
        throw const FormatException('shared_history_job_missing');
      }
      final progress = await readShareJobProgress(
        db: db,
        scope: scope,
        job: persisted,
      );
      if (progress.phase != ShareUploadPhase.complete) _outstanding();
    }
    if (checkpoints.any((ref) => !_meta.containsKey('$prefix$ref'))) {
      throw const FormatException('shared_history_job_orphan');
    }
    if (checkpoints.isNotEmpty) await _verifyCheckpointJournal();
  }

  Future<void> _verifyCheckpointJournal() async {
    // checkedIn writes these values from one saved event. ACK compaction
    // retains its content hashes, while later observations get new event IDs.
    final broken = await db.rawQuery(r'''
      SELECT 1 FROM meta cp
      LEFT JOIN source_journal j
        ON j.event_id = json_extract(cp.value,'$.journal_event_id')
      WHERE cp.key GLOB 'share_full_sync:v1:*:collected:*'
        AND (j.event_id IS NULL OR j.personal_save_state != 'saved'
          OR j.source_report_id IS NOT json_extract(cp.value,'$.source_id')
          OR j.source_revision IS NOT json_extract(cp.value,'$.journal_revision')
          OR j.eligible IS NOT json_extract(cp.value,'$.eligible')
          OR json_extract(CASE WHEN json_valid(j.raw_event_json)
              THEN j.raw_event_json END,'$.raw.sha256')
            IS NOT json_extract(cp.value,'$.raw_sha256')
          OR json_extract(CASE WHEN json_valid(j.raw_event_json)
              THEN j.raw_event_json END,'$.supplement_sha256')
            IS NOT json_extract(cp.value,'$.supplement_sha256'))
      LIMIT 1
    ''');
    if (broken.isNotEmpty) {
      throw const FormatException('shared_history_job_checkpoint_origin');
    }
  }

  Future<ShareUploadScope?> _jobScope(String ref) async {
    if (_transportAccounts.length > 64) {
      throw const FormatException('shared_history_job_scope_limit');
    }
    final candidates = <ShareUploadScope>{};
    for (final account in _transportAccounts) {
      final scope = await _jobScopeForAccount(ref, account);
      if (scope != null) candidates.add(scope);
    }
    return candidates.singleOrNull;
  }

  Future<ShareUploadScope?> _jobScopeForAccount(
    String ref,
    String owner,
  ) async {
    final rows = await db.rawQuery(
      '''
      SELECT DISTINCT j.project_namespace,j.local_dataset_id,j.dataset_key,j.consent_grant_id
      FROM source_journal j WHERE j.contributor_fingerprint=? AND j.dataset_key IS NOT NULL
      AND j.consent_grant_id IS NOT NULL LIMIT 257''',
      [normalContributor(owner)],
    );
    if (rows.length > 256) {
      throw const FormatException('shared_history_job_scope_limit');
    }
    final scopes = [
      for (final row in rows)
        ShareUploadScope(
          projectNamespace: _requiredText(row['project_namespace']),
          ownerId: owner,
          datasetKey: _requiredText(row['dataset_key']),
          localDatasetId: _requiredText(row['local_dataset_id']),
          consentGrantId: _requiredText(row['consent_grant_id']),
        ),
    ];
    return scopes
        .where((scope) => normalObligationScope(scope) == ref)
        .singleOrNull;
  }

  Future<void> _transport() async {
    for (final row in await _rows('v3_source_queue', [
      'scope',
      'item_id',
      'delivery',
    ])) {
      _requiredText(row['scope']);
      _requiredText(row['item_id']);
      switch (row['delivery']) {
        case 'pending':
          _outstanding();
        case 'delivered' || 'superseded':
          break;
        default:
          throw const FormatException('shared_history_queue');
      }
    }
    for (final row in await _rows('v3_source_cursor', ['scope', 'complete'])) {
      _requiredText(row['scope']);
      if (row['complete'] == 0) {
        _outstanding();
      } else if (row['complete'] != 1) {
        throw const FormatException('shared_history_cursor');
      }
    }
    for (final row in await _rows('legacy_outbox_scan', [
      'scope',
      'complete',
    ])) {
      _requiredText(row['scope']);
      if (row['complete'] == 0) {
        _outstanding();
      } else if (row['complete'] != 1) {
        throw const FormatException('shared_history_legacy_scan');
      }
    }
    // All transport relations are keyed by the persisted storage scope and event, never just event ID.
    final events = <(String, String), Map<String, Map<String, Object?>>>{};
    final heads = <(String, String)>{};
    if (_tables.contains('v3_client_state')) {
      final payloadBytes =
          (await db.rawQuery(
                'SELECT COALESCE(SUM(length(CAST(value AS BLOB))),0) n FROM v3_client_state',
              )).single['n']
              as int;
      if (payloadBytes > 16 * 1024 * 1024) {
        throw const FormatException('shared_history_payload_limit');
      }
    }
    for (final row in await _rows('v3_client_state', [
      'scope',
      'key',
      'value',
    ])) {
      final scope = _requiredText(row['scope']),
          key = _requiredText(row['key']);
      final value = _object(row['value']);
      if (key.startsWith('head:')) {
        final event = value['event'];
        if (event is! Map) throw const FormatException('shared_history_head');
        heads.add((scope, _requiredText(event['event_id'])));
      }
      final separator = key.indexOf(':');
      if (separator < 1 || separator == key.length - 1) {
        continue; // The frozen reader validates non-event keys.
      }
      final type = key.substring(0, separator),
          id = key.substring(separator + 1);
      if (!const {
        'batch',
        'qbatch',
        'renewal',
        'quarantined',
        'superseded',
        'ack',
        'qack',
        'late_ack',
        'receipt',
        'receipt_due',
        'tracking',
      }.contains(type)) {
        continue;
      }
      final event = events.putIfAbsent((scope, id), () => {});
      if (event.containsKey(type)) {
        throw const FormatException('shared_history_transport_duplicate');
      }
      event[type] = value;
    }
    final frozen = await inspectRecoveryFrozenSnapshot(
      db,
      secureReadSet: secure,
    );
    switch (frozen.disposition) {
      case RecoveryFrozenDisposition.invalid ||
          RecoveryFrozenDisposition.unsupported ||
          RecoveryFrozenDisposition.unreadable:
        throw const FormatException('shared_history_transport_unknown');
      case RecoveryFrozenDisposition.remoteUnknown:
        _outstanding();
      case RecoveryFrozenDisposition.coherent ||
          RecoveryFrozenDisposition.empty:
        if (frozen.frozenRequestCount > 0) _outstanding();
    }
    for (final entry in events.entries) {
      final event = entry.value;
      final receipt = event['receipt'];
      final due = event['receipt_due'];
      final tracking = event['tracking'];
      final acknowledgement = (tracking?['ack'] as Map?)?['results'];
      final rejected =
          acknowledgement is List &&
          acknowledgement.length == 1 &&
          acknowledgement.single is Map &&
          (acknowledgement.single as Map)['status'] == 'rejected';
      final terminal =
          v3ReceiptPollingFinished(receipt) ||
          rejected ||
          v3ServerSupersededTrackingCandidate(tracking);
      if (due != null &&
          (receipt == null && event['tracking'] == null || terminal)) {
        throw const FormatException('shared_history_polling_relation');
      }
      if (receipt != null && receipt['_validated'] != true) {
        throw const FormatException('shared_history_receipt');
      }
      if (event.containsKey('renewal') ||
          event.containsKey('batch') ||
          !terminal) {
        _outstanding();
        continue;
      }
      _terminalEvents.add(entry.key);
      if (tracking != null) {
        final observation = tracking['observation'];
        final owner = tracking['account_id'];
        if (owner is String && owner.isNotEmpty) _transportAccounts.add(owner);
        final journalId = observation is Map
            ? observation['journal_event_id']
            : null;
        if (journalId is String && journalId.isNotEmpty) {
          _settledJournal.putIfAbsent(journalId, () => []).add(tracking);
        }
      }
    }
    if (heads.difference(_terminalEvents).isNotEmpty) _outstanding();
    await _legacyHandoff();
  }

  Future<void> _legacyHandoff() async {
    final handoffs = <String, Map<String, Object?>>{};
    for (final row in await _rows('legacy_outbox_handoff', [
      'origin',
      'value',
    ])) {
      final origin = _requiredText(row['origin']);
      final value = readLegacyOwnedMetadata(row['value']);
      final scope = value['storage_scope'];
      final stage = value['stage'];
      final event = value['event_id'];
      if (value['origin'] != origin ||
          !_text(scope) ||
          !_text(value['item_id']) ||
          !const {
            'reserved',
            'event_bound',
            'sealed_history',
          }.contains(stage)) {
        throw const FormatException('shared_history_handoff');
      }
      handoffs[origin] = value;
      if (stage == 'reserved' ||
          event is! String ||
          !_terminalEvents.contains((scope as String, event))) {
        _outstanding();
      }
    }
    for (final row in await _rows('legacy_outbox_handoff_items', [
      'origin',
      'item_id',
      'storage_scope',
      'stage',
    ])) {
      final value = handoffs[row['origin']];
      if (value == null ||
          value['item_id'] != row['item_id'] ||
          value['storage_scope'] != row['storage_scope'] ||
          value['stage'] != row['stage']) {
        throw const FormatException('shared_history_handoff_index');
      }
    }
    final dispositions = <String, Map<String, Object?>>{};
    final settledOrigins = <String>{};
    for (final row in await _rows('legacy_outbox_disposition', [
      'id',
      'version',
      'decision',
      'value',
      'origin',
    ])) {
      final id = _requiredText(row['id']);
      final decision = row['decision'];
      final value = readLegacyOwnedMetadata(row['value']);
      if (value['id'] != id ||
          value['decision'] != decision ||
          value['version'] != row['version'] ||
          value['version'] is! int) {
        throw const FormatException('shared_history_disposition');
      }
      dispositions[id] = value;
      switch (decision) {
        case 'waiting' || 'transferred':
          _outstanding();
        case 'closed_stored' || 'closed_unsent' || 'sealed':
          final handoff = handoffs[row['origin']];
          final scope = handoff?['storage_scope'], event = handoff?['event_id'];
          if (scope is! String ||
              event is! String ||
              !_terminalEvents.contains((scope, event))) {
            _outstanding();
          } else {
            settledOrigins.add(_requiredText(row['origin']));
          }
        default:
          throw const FormatException('shared_history_disposition');
      }
    }
    for (final row in await _rows('legacy_outbox_history', [
      'id',
      'version',
      'value',
    ])) {
      final value = readLegacyOwnedMetadata(row['value']);
      final current = dispositions[row['id']];
      final version = row['version'];
      if (value['id'] != row['id'] ||
          value['version'] != version ||
          version is! int ||
          current == null ||
          version >= (current['version'] as int)) {
        throw const FormatException('shared_history_legacy_history');
      }
    }
    for (final row in await _rows('legacy_outbox_resolution', [
      'origin',
      'seq',
      'id',
      'digest',
    ])) {
      final origin = _requiredText(row['origin']);
      final sequence = row['seq'];
      if (!_text(row['id']) ||
          sequence is! int ||
          sequence < 1 ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(_requiredText(row['digest'])) ||
          !dispositions.values.any(
            (value) =>
                value['origin'] == origin &&
                value['resolution_seq'] is int &&
                (value['resolution_seq'] as int) >= sequence,
          )) {
        throw const FormatException('shared_history_resolution');
      }
      if (!settledOrigins.contains(origin)) _outstanding();
    }
    for (final row in await _rows('legacy_outbox_deferred_scan', [
      'scope',
      'next_retry_ms',
      'value',
    ])) {
      _requiredText(row['scope']);
      if (row['next_retry_ms'] is! int || _object(row['value']).isEmpty) {
        throw const FormatException('shared_history_deferred_scan');
      }
      _outstanding();
    }
  }

  Future<void> _backfill(Set<String> ownershipKeys) async {
    for (final row in await _rows('raw_backfill_items', [
      'run_id',
      'state',
      'detail_json',
    ])) {
      _requiredText(row['run_id']);
      _object(row['detail_json']);
      final state = _requiredText(row['state']);
      switch (state) {
        case 'stored' || 'not_eligible':
          break;
        case 'pending' || 'queued' || 'hold' || 'raw_unavailable':
          _outstanding();
        default:
          throw const FormatException('shared_history_backfill_state');
      }
    }
    for (final row in await _rows('raw_backfill_supplements', [
      'kind',
      'status',
    ])) {
      final status = _requiredText(row['status']);
      switch (row['kind']) {
        case 'rating' || 'photo':
          if (status == 'success' || status == 'none') break;
          if (status != 'failure' && !status.startsWith('failure:')) {
            throw const FormatException('shared_history_supplement');
          }
          _outstanding();
        case 'list':
          if (_object(status).isEmpty) {
            throw const FormatException('shared_history_supplement');
          }
          _outstanding();
        default:
          throw const FormatException('shared_history_supplement_kind');
      }
    }
    for (final entry in _meta.entries) {
      final key = entry.key, value = entry.value;
      if (key.startsWith('share_full_sync:v1:') ||
          ownershipKeys.contains(key)) {
        continue;
      }
      if (key.startsWith(ConsentHistory.resetSqlReceiptPrefix)) {
        ConsentHistory.validateResetSqlReceipt(key, value);
        _outstanding();
      } else if (key.startsWith('raw_receipt:')) {
        if (value != 'stored' ||
            !_rawStoredJournal.contains(key.substring('raw_receipt:'.length))) {
          throw const FormatException('shared_history_raw_receipt');
        }
      } else if (key == 'raw_backfill') {
        final marker = _object(value);
        _readBackfillMarker(marker);
        _requireStored(
          _datasets.contains(marker['local_dataset_id']), 'backfill_dataset',
        );
        if (marker['state'] != 'done') _outstanding();
      } else if (key == 'offline_capture') {
        _readOfflineCapture(value, _datasets);
      } else if (key == firstShareConfirmationKey) {
        final confirmation = FirstShareConfirmation.parse(value);
        final savedOrigin = _meta['sharing_capture_origin_v1'];
        final revision = savedOrigin == null
            ? 0
            : _object(savedOrigin)['revocation_revision'];
        _requireStored(
          _connectionId.hasMatch(confirmation.id) &&
              confirmation.database == _meta['db_incarnation'] &&
              revision is int && confirmation.revocation <= revision,
          'first_share_confirmation',
        );
        final scope = _object(value)['scope'];
        if (!_meta.containsKey('share_full_sync:v1:$scope')) _outstanding();
      } else if (const {
            'revoke_pending',
            'raw_login_manual',
            'raw_login_pauses',
            'writer_reconnect_pending_v1',
            'official_account_change_shared_scope_v1',
            'raw_backfill_retry',
          }.contains(key) ||
          key.startsWith('deletion_pending:')) {
        _readPendingMeta(key, value);
        if (key == 'writer_reconnect_pending_v1') {
          _requireStored(
            _datasets.contains(_object(value)['local']), 'reconnect_dataset',
          );
        }
        _outstanding();
      } else if (key == 'ingest_status') {
        _readIngestStatus(value);
      } else if (key == 'client_notice') {
        if (!_validStoredNotice(_object(value))) {
          throw const FormatException('shared_history_client_notice');
        }
      } else if (key == 'client_notice_shown') {
        if (_object(value).entries.any((entry) =>
            !_digest.hasMatch(entry.key) || entry.value is! int ||
            (entry.value as int) < 0)) {
          throw const FormatException('shared_history_client_notice_shown');
        }
      } else if (key == 'client_upgrade_required') {
        if (value != 'true' &&
            !RegExp(r'^[0-9]+(?:\.[0-9]+){2}(?:[+-][0-9A-Za-z.-]+)?$').hasMatch(value)) {
          throw const FormatException('shared_history_client_upgrade');
        }
        _outstanding();
      } else if (key.startsWith('v3_status:')) {
        _readV3Status(key.substring('v3_status:'.length), value);
      } else if (key == 'fine_estimate_resend_done' ||
          key == 'fine_estimate_resend_cursor_version') {
        if (!_resendVersion.hasMatch(value)) {
          throw const FormatException('shared_history_fine_resend_version');
        }
        if (key == 'fine_estimate_resend_cursor_version' &&
            _meta['fine_estimate_resend_done'] != value) {
          _outstanding();
        }
      } else if (key == 'fine_estimate_resend_cursor') {
        // The writer uses the empty string as the initial-page cursor.
        if ((value.isNotEmpty && value.trim().isEmpty) || !_resendVersion.hasMatch(
          _meta['fine_estimate_resend_cursor_version'] ?? '',
        )) {
          throw const FormatException('shared_history_fine_resend_scope');
        }
      } else if (key.startsWith('rebuild_guide_ack:')) {
        final scope = key.substring('rebuild_guide_ack:'.length).split('|');
        if (scope.length != 3 || scope.first.trim().isEmpty ||
            !_datasets.contains(scope[1]) || !validCaptureOriginUtc(value)) {
          throw const FormatException('shared_history_rebuild_guide');
        }
      } else if (key.startsWith('rebuild_offered_gaps:')) {
        final run = key.substring('rebuild_offered_gaps:'.length);
        final gaps = jsonDecode(value);
        final job = _rebuilds[run];
        if (job == null || gaps is! List ||
            gaps.any((id) => !_text(id)) || gaps.toSet().length != gaps.length) {
          throw const FormatException('shared_history_rebuild_gaps');
        }
        if (job.finished && const {'completed','completed_with_gaps'}.contains(job.state)) {
          final failures = _rebuildFailures[run] ?? const <String>{};
          if (gaps.length != failures.length ||
              !gaps.every(failures.contains) ||
              (job.state == 'completed_with_gaps') != gaps.isNotEmpty) {
            throw const FormatException('shared_history_rebuild_gap_binding');
          }
        }
        if (!job.finished) _outstanding();
      } else if (key.startsWith('rebuild_shared_pending_v1:')) {
        final run = key.substring('rebuild_shared_pending_v1:'.length);
        final marker = _object(value);
        final job = _rebuilds[run];
        // 개인 DB 에서 완료한 run(이슈 152)의 게시 근거는 공유 `rebuild_jobs` 에 짝이 없다. 이 표식만 공유에 남고,
        // origin 으로 구별한다. 구판이 적은 표식은 그대로 공유 완료 행과 맞춰 본다.
        final personalOrigin = marker['origin'] == 'personal_v2';
        if (!_keys(marker, {
              'run_id',
              'local_dataset_id',
              'state',
              'updated_at',
              if (personalOrigin) 'origin',
            }) ||
            (personalOrigin ? job != null : job == null) ||
            marker['run_id'] != run ||
            !_matches(_connectionId, marker['local_dataset_id']) ||
            !_datasets.contains(marker['local_dataset_id']) ||
            (!personalOrigin &&
                (marker['local_dataset_id'] != job!.dataset ||
                    !job.finished ||
                    !const {'completed', 'completed_with_gaps'}
                        .contains(job.state))) ||
            marker['state'] != 'pending' ||
            !validCaptureOriginUtc(marker['updated_at'])) {
          throw const FormatException('shared_history_rebuild_pending');
        }
        _outstanding();
      } else if (key == 'sharing_capture_origin_v1') {
        _readCaptureOrigin(value, _meta['db_incarnation'], _datasets);
      } else if (key == 'access_explicit_denial_v1') {
        _requireStored(
          explicitAccessDenial(value) &&
              _counter(_meta['access_denial_revision_v1'] ?? '', min: 1),
          'access_denial_binding',
        );
      } else if (key == 'consent_record_pending' ||
          key == 'consent_record_pending_v1') {
        // v2.7.5 가 서버 동의 저장 직후 로컬 기록 전에 남기는 지문. 기록이 아직
        // 남지 않았으므로 남은 일이다. 지문 형식 손상만 unknown.
        if (!_fingerprint.hasMatch(value)) {
          throw const FormatException('shared_history_consent_pending');
        }
        _outstanding();
      } else if (key.startsWith('v3_activation:')) {
        // 완료된 활성화 스탬프. 실제 미전송 항목은 outbox/v3_source_queue/
        // v3_client_state 가 따로 추적하므로 형식이 맞으면 중립이다.
        if (!validV3ActivationMeta(key, value)) {
          throw const FormatException('shared_history_v3_activation');
        }
      } else if (key.startsWith('official_account_change_receipt:')) {
        // 기록을 마친 변경 영수증. 진행 중 변경은
        // `official_account_change_shared_scope_v1` 이 따로 남은 일로 판정한다.
        if (!validLegacyOfficialChangeReceipt(key, value)) {
          throw const FormatException('shared_history_official_receipt');
        }
      } else if (key.startsWith('ccpass:')) {
        if (!validOldCatchupMeta(key, value, _meta)) {
          throw const FormatException('shared_history_catchup_pass');
        }
        // `done`·`superseded` 는 끝난 pass, 나머지는 아직 남은 일이다.
        if (isOldCatchupPassPending(value)) _outstanding();
      } else if (key.startsWith('ccjobx:') ||
          key.startsWith('ccpassk:') ||
          key.startsWith('ccjobp:') ||
          key.startsWith('ccrate:')) {
        // 종결 오버레이·포인터·목록·속도제한 창. 실제 진행 여부는 참조되는
        // `ccpass:` 가 결정하므로 형식이 맞으면 중립이다.
        if (!validOldCatchupMeta(key, value, _meta)) {
          throw const FormatException('shared_history_catchup_overlay');
        }
      } else if (key.startsWith('ccm:')) {
        // 중복 방지 마커. 실제 미전송 이벤트는 다른 표가 추적한다.
        _readCatchupMarker(key, value);
      } else if (key.startsWith('rebuild_manifest:')) {
        final run = key.substring('rebuild_manifest:'.length);
        final job = _rebuilds[run];
        _object(value); // 진단 스냅숏은 JSON 객체여야 한다.
        if (job == null) {
          throw const FormatException('shared_history_rebuild_manifest');
        }
        // 열린 rebuild job은 이미 상위 `_journalAndRuns()`의 rebuild_jobs 검사
        // (`:739`의 `if (!finished) _outstanding()`)와 `_backfill()`의 job 검사
        // (`:1384`)가 outstanding으로 판정한다. 이 줄은 그 판정과 방어적으로
        // 겹치는 가드일 뿐 판정 근거가 아니다.
        if (!job.finished) _outstanding();
      } else {
        _readStoreMeta(key, value, database: _meta['db_incarnation']);
      }
    }
  }
}
