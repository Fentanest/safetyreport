import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:sqflite/sqflite.dart';

import '../../backfill_progress.dart' show ProgressStates;
import '../../sharing/sharing_status.dart';
import '../../sharing/first_share_confirmation.dart';
import '../../upload/share_upload_service.dart' show ShareUploadWaitReason;
import '../../v3/normal_observation.dart' show normalObservationColumns;
import '../../v3/wire.dart' show v3Hash;
import '../../diagnostics/runtime_diagnostics.dart' show LegacyRecoveryHistoryInput;
import 'control_recovery_types.dart';

import '../../reconfirmation/reconfirmation_record.dart';

part 'legacy_writer_evidence.dart';

const _absent = RecoveryIntakeReadStatus.absent;
const _present = RecoveryIntakeReadStatus.present;
const _malformed = RecoveryIntakeReadStatus.malformed;
const _unreadable = RecoveryIntakeReadStatus.unreadable;

typedef LegacyProducerInventory = ({
  RecoveryIntakeReadStatus sharedJournal,
  RecoveryIntakeReadStatus sharedAccessEvidence,
  RecoveryIntakeReadStatus recoveryHistory,
  RecoveryIntakeReadStatus unclassified,
  LegacyWriterEvidence writers,
});

const unreadableLegacyProducerInventory = (
  sharedJournal: _unreadable,
  sharedAccessEvidence: _unreadable,
  recoveryHistory: _unreadable,
  unclassified: _unreadable,
  writers: _unreadableWriters,
);

final _cloud = RegExp(
  r'^cloud_availability:([a-f0-9]{16}|unconfigured)(?::(failures|server_wait_v1))?$',
);
final _probe = RegExp(
  r'^cloud_availability:([a-f0-9]{16}|unconfigured):probe$',
);
final _job = RegExp(r'^share_full_sync:v1:([a-f0-9]{64})(?::collected:(.+))?$');
final _uuid = RegExp(
  r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
);
final _sha = RegExp(r'^[a-f0-9]{64}$');
final _positiveDecimal = RegExp(r'^[1-9][0-9]*$');
final _leaseOwner = RegExp(r'^p1:([1-9][0-9]*):([0-9]+|x):(.+)$');
final _label = RegExp(r'^[a-z0-9_]{1,40}$');
final _day = RegExp(r'^[0-9]{4}-[0-9]{2}-[0-9]{2}$');

bool _matches(RegExp grammar, Object? value) =>
    value is String && grammar.firstMatch(value)?.end == value.length;
bool _unsigned(Object? value) => value is int && value >= 0;
bool _text(Object? value) => value is String && value.trim().isNotEmpty;
bool _date(Object? value) {
  if (value is! String || !_matches(_day, value)) return false;
  final parsed = DateTime.tryParse('${value}T00:00:00Z');
  return parsed != null && parsed.toIso8601String().substring(0, 10) == value;
}

Object? _decode(Object? raw) {
  if (raw is! String) return null;
  try {
    return jsonDecode(raw);
  } on FormatException {
    return null;
  }
}

bool _keys(Map row, Set<String> required, [Set<String> optional = const {}]) =>
    required.every(row.containsKey) &&
    row.keys.every((key) => required.contains(key) || optional.contains(key));

bool _journal(String key, Object? raw) {
  if (key == 'raw_backfill_unstick') return raw == '2026-10-22.1';
  final row = _decode(raw);
  if (row is! Map || !_date(row['day'])) return false;
  if (key == 'raw_backfill_pace') {
    return _keys(row, {'day', 'fg', 'bg'}) &&
        _unsigned(row['fg']) &&
        _unsigned(row['bg']);
  }
  if (!_keys(row, {'day', 'at', 'key'}) || row['at'] is! int) return false;
  final progress = _decode(row['key']);
  return progress is List &&
      progress.length == 7 &&
      ProgressStates.all.contains(progress[0]) &&
      (progress[1] == null || _matches(_label, progress[1])) &&
      (progress[2] == null ||
          (progress[0] == 'paused' && _matches(_label, progress[2]))) &&
      const {'ok', 'retry', 'manual_required'}.contains(progress[3]) &&
      progress.skip(4).every((value) => value is bool);
}

bool _pause(Object? raw) {
  final row = _decode(raw);
  if (row is! Map ||
      !_keys(row, {
        'paused',
        'resume_at',
        'wake_at',
        'message',
        'source',
        'saved_at',
      }) ||
      row['paused'] != true ||
      !const {'status', '503'}.contains(row['source']) ||
      row['saved_at'] is! int ||
      (row['message'] != null && !_text(row['message']))) {
    return false;
  }
  final resume = row['resume_at'];
  final wake = row['wake_at'];
  return (resume == null && wake == null) ||
      (resume is int && wake is int && wake >= resume && wake - resume <= 120);
}

/// 구판·현행 공유 저장소에서 운영·중립으로 남는 meta 키의 공용 목록.
/// 재확인 intake와 공유 스냅샷 의무 판정이 같은 목록을 쓴다(사본 금지).
const sharedOperationalMetaKeys = {
  'manifest_scope',
  'upload_pause',
  'progress_report.last',
  'progress_report.maintenance',
  'progress_report.result',
  'raw_backfill_pace',
  'raw_backfill_progress_call',
  'last_status_work_at',
};

// 데이터셋 id 는 UUID 형식이다(`LocalDbService.pcImportCurrentMetaPrefix` 의 suffix).
final _datasetUuid = RegExp(
  r'^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$',
);

/// `raw_backfill_pace`·`raw_backfill_progress_call` 저장값이 그 키의 형식인가.
bool validRawBackfillProgressMeta(String key, Object? raw) =>
    (key == 'raw_backfill_pace' || key == 'raw_backfill_progress_call') &&
    _journal(key, raw);

/// `upload_pause` 저장값이 일시 운영 상태 형식인가.
bool validUploadPauseMeta(Object? raw) => _pause(raw);

/// `last_status_work_at` 저장값이 정규 UTC ISO-8601 시각인가.
bool validLastStatusWorkAt(Object? raw) =>
    validCaptureOriginUtc(raw) &&
    DateTime.parse(raw as String).toIso8601String() == raw;

/// `LocalDbService.pcImportCurrentMetaPrefix` 와 같은 접두어.
const pcImportCurrentMetaPrefix = 'pc_import_current:';

/// 구판 PC 가져오기 완료 기준선(`pc_import_current:<dataset>`)의 형식인가.
/// suffix 는 데이터셋 UUID, 값은 비어 있지 않은 버전 문자열이다.
bool validPcImportCurrentMeta(String key, Object? raw) =>
    key.startsWith(pcImportCurrentMetaPrefix) &&
    _matches(
      _datasetUuid,
      key.substring(pcImportCurrentMetaPrefix.length),
    ) &&
    _text(raw);

bool _jobValid(String scope, Object? raw) {
  final row = _decode(raw);
  return row is Map &&
      _keys(
        row,
        {
          'scope',
          'generation',
          'paused',
          'collection_complete',
          'created_reason',
          'phase',
          'updated_at',
          'next_retry_ms',
        },
        {'token', 'wait_reason'},
      ) &&
      row['scope'] == scope &&
      _unsigned(row['generation']) &&
      row['paused'] is bool &&
      row['collection_complete'] is bool &&
      const {
        'consentGranted',
        'existingConsentRecoveryConfirmed',
        'recoverConfirmedStart',
        'existingConsentAfterUpdate',
      }.contains(row['created_reason']) &&
      const {
        'queued',
        'collecting',
        'waiting',
        'confirming',
        'paused',
      }.contains(row['phase']) &&
      validCaptureOriginUtc(row['updated_at']) &&
      (row['next_retry_ms'] == null || row['next_retry_ms'] is int) &&
      (row['token'] == null || _matches(_uuid, row['token'])) &&
      (row['wait_reason'] == null ||
          ShareUploadWaitReason.values.any((reason) => reason.name == row['wait_reason']));
}

bool _collected(String source, Object? raw, Map<String, Object?>? sql) {
  final row = _decode(raw);
  if (row is! Map ||
      !_keys(row, {
        'source_id',
        'journal_event_id',
        'journal_revision',
        'eligible',
        'raw_ready',
        'raw_sha256',
        'supplement_sha256',
        'saved_at',
      }) ||
      row['source_id'] != source ||
      !_text(row['journal_event_id']) ||
      !_unsigned(row['journal_revision']) ||
      row['eligible'] is! bool ||
      row['raw_ready'] is! bool ||
      !validCaptureOriginUtc(row['saved_at']) ||
      sql == null) {
    return false;
  }
  final rawSha = row['raw_sha256'];
  final supplementSha = row['supplement_sha256'];
  return (rawSha == null || _matches(_sha, rawSha)) &&
      (supplementSha == null || _matches(_sha, supplementSha)) &&
      row['raw_ready'] == (rawSha != null && supplementSha != null) &&
      sql['source_report_id'] == source &&
      sql['event_id'] == row['journal_event_id'] &&
      sql['source_revision'] == row['journal_revision'] &&
      sql['personal_save_state'] == 'saved' &&
      (row['raw_ready'] == true || sql['blocked_reason'] == 'raw_required') &&
      (sql['eligible'] == 0 || sql['eligible'] == 1) &&
      row['eligible'] == (sql['eligible'] == 1) &&
      rawSha == sql['raw_sha256'] &&
      supplementSha == sql['supplement_sha256'];
}

RecoveryIntakeReadStatus _merge(RecoveryIntakeReadStatus current, bool valid) =>
    combineLegacyReads([current, valid ? _present : _malformed]);

/// `cloud_availability:<namespace>` 계열 meta 키를 해석한다. 전체 일치가 아니면 null.
/// D228 legacy intake 분류와 중립 판정기가 같은 규칙을 쓰도록 여기 한 곳에 둔다.
({String namespace, String? suffix})? parseCloudAvailabilityMetaKey(String key) {
  final match = _cloud.firstMatch(key);
  if (match == null || match.end != key.length) return null;
  return (namespace: match[1]!, suffix: match[2]);
}

/// [parseCloudAvailabilityMetaKey]가 아는 키의 저장값이 그 키의 형식에 맞는가.
/// 서버 대기 3키(마감 시각·연속 실패 수·정책)는 모두 일시 운영 상태다.
bool isValidCloudAvailabilityMetaValue(String key, Object? value) {
  final parsed = parseCloudAvailabilityMetaKey(key);
  if (parsed == null) return false;
  return switch (parsed.suffix) {
    'failures' => _matches(_positiveDecimal, value),
    'server_wait_v1' => value == '429' || value == '503',
    _ => validCaptureOriginUtc(value),
  };
}

/// 서버 대기 확인 잠금(`cloud_availability:<namespace>:probe`)의 이름인가.
bool isCloudAvailabilityProbeLeaseName(String name) => _matches(_probe, name);

/// 확인 잠금 행이 이름·소유자·만료 형식을 갖췄는가(일시 운영 상태로만 인정).
bool isValidCloudAvailabilityProbeLease(Map<String, Object?> row) {
  final name = row['name'];
  if (name is! String || !isCloudAvailabilityProbeLeaseName(name)) return false;
  final owner = row['owner'];
  final processOwner = owner is String ? _leaseOwner.firstMatch(owner) : null;
  final validOwner =
      _matches(_uuid, owner) ||
      (processOwner != null && _matches(_uuid, processOwner[3]));
  return validOwner && validCaptureOriginUtc(row['until']);
}

/// Classifies historical producer rows alongside the unchanged ordinary intake.
/// The projection is private evidence and grants no authority.
LegacyProducerInventory classifyLegacyProducerRows({
  required Map<String, Object?> meta,
  required bool Function(String) knownMeta,
  required List<Map<String, Object?>>? leases,
  required Map<String, Map<String, Object?>?> collectedSql,
  required Set<String> failedCollectedReads,
  required bool Function(String) knownLease,
  RecoveryIntakeReadStatus challengeRecovery = _absent,
  RecoveryIntakeReadStatus challengePending = _absent,
  void Function(LegacyRecoveryHistoryInput)? onMalformedRecovery,
}) {
  var journal = _absent;
  var access = _absent;
  var recovery = leases == null ? _unreadable : _absent;
  var residual = _absent;
  final writers = {
    _WriterKind.recovery: challengeRecovery,
    _WriterKind.pending: challengePending,
  };
  void addWriter(_WriterKind kind, RecoveryIntakeReadStatus state) {
    writers[kind] = combineLegacyReads([writers[kind] ?? _absent, state]);
  }

  for (final MapEntry(:key, :value) in meta.entries) {
    final job = _job.firstMatch(key);
    final kind = _writerKind(key);
    if (kind != null) {
      final valid = _validWriterMeta(key, value, meta);
      if (!valid && kind == _WriterKind.neutral) {
        onMalformedRecovery?.call(LegacyRecoveryHistoryInput.statusTimestamp);
      }
      if (!valid && kind == _WriterKind.recovery) {
        onMalformedRecovery?.call(LegacyRecoveryHistoryInput.authGeneration);
      }
      addWriter(
        kind,
        !valid
            ? _malformed
            : kind == _WriterKind.neutral
            ? _absent
            : _present,
      );
    } else if (const {
      'raw_backfill_unstick',
      'raw_backfill_pace',
      'raw_backfill_progress_call',
    }.contains(key)) {
      journal = _merge(journal, _journal(key, value));
    } else if (key == 'upload_pause') {
      access = _merge(access, _pause(value));
    } else if (key == localCaptureOriginMetaKey) {
      final decoded = _decode(value);
      final origin = LocalCaptureOrigin.tryParse(decoded);
      // Historical producer evidence requires the stored writer's full shape.
      final valid =
          decoded is Map &&
          origin != null &&
          (origin.isKnownGrant
              ? decoded.containsKey('db_incarnation') &&
                    validCaptureOriginUtc(decoded['recorded_at']) &&
                    (!decoded.containsKey('contributor_fingerprint') ||
                        origin.contributorFingerprint != null) &&
                    (!decoded.containsKey('connection_id') ||
                        origin.connectionId != null) &&
                    (!decoded.containsKey('writer_epoch') ||
                        origin.writerEpoch != null) &&
                    (origin.dbIncarnation == null ||
                        (_matches(_uuid, origin.dbIncarnation) &&
                            origin.dbIncarnation == meta['db_incarnation']))
              : decoded.length == 2 &&
                    validCaptureOriginUtc(decoded['revoked_at']));
      access = _merge(access, valid);
    } else if (key == 'consent_record_pending_v1') {
      access = _merge(access, _matches(RegExp(r'^[0-9a-f]{32}$'), value));
    } else if (parseCloudAvailabilityMetaKey(key) != null) {
      access = _merge(access, isValidCloudAvailabilityMetaValue(key, value));
    } else if (job != null && job.end == key.length) {
      final source = job[2];
      final scope = job[1]!;
      journal = failedCollectedReads.contains(key)
          ? combineLegacyReads([journal, _unreadable])
          : _merge(
              journal,
              source == null
                  ? _jobValid(scope, value)
                  : _jobValid(scope, meta['share_full_sync:v1:$scope']) &&
                        _collected(source, value, collectedSql[key]),
            );
    } else if (!knownMeta(key)) {
      onMalformedRecovery?.call(LegacyRecoveryHistoryInput.communityMeta);
      residual = _malformed;
    }
  }
  for (final row in leases ?? const <Map<String, Object?>>[]) {
    final name = row['name'];
    final owner = row['owner'];
    if (name is! String) {
      onMalformedRecovery?.call(LegacyRecoveryHistoryInput.leaseName);
      residual = _malformed;
      continue;
    }
    if (name == 'auth_refresh') {
      final valid = validLegacyAuthRefreshLease(row);
      if (!valid) onMalformedRecovery?.call(LegacyRecoveryHistoryInput.authRefreshLease);
      addWriter(
        _WriterKind.recovery,
        valid ? _present : _malformed,
      );
      continue;
    }
    final probe = isCloudAvailabilityProbeLeaseName(name);
    final job = _job.firstMatch(name);
    final fullSync = job?.end == name.length && job?[2] == null;
    if (!probe &&
        !fullSync &&
        !const {'raw_backfill', 'revoke', 'v3-attestation'}.contains(name)) {
      if (!knownLease(name)) {
        onMalformedRecovery?.call(LegacyRecoveryHistoryInput.leaseName);
        residual = _malformed;
      }
      continue;
    }
    final bool valid;
    if (probe) {
      // 확인 잠금은 중립 판정기와 같은 형식 검사를 쓴다.
      valid = isValidCloudAvailabilityProbeLease(row);
    } else {
      final validOwner = switch (name) {
        'raw_backfill' || 'revoke' =>
          owner is String &&
              owner.startsWith(
                name == 'revoke' ? 'revoke:' : 'raw-backfill:',
              ) &&
              _matches(_uuid, owner.substring(owner.indexOf(':') + 1)),
        _ => _matches(_uuid, owner),
      };
      valid = validOwner && validCaptureOriginUtc(row['until']);
    }
    if (!valid) onMalformedRecovery?.call(LegacyRecoveryHistoryInput.leaseValue);
    recovery = _merge(recovery, valid);
  }
  return (
    sharedJournal: journal,
    sharedAccessEvidence: access,
    recoveryHistory: recovery,
    unclassified: residual,
    writers: (
      journal: writers[_WriterKind.journal] ?? _absent,
      receipt: writers[_WriterKind.receipt] ?? _absent,
      access: writers[_WriterKind.access] ?? _absent,
      recovery: writers[_WriterKind.recovery] ?? _absent,
      pending: writers[_WriterKind.pending] ?? _absent,
      neutral: writers[_WriterKind.neutral] ?? _absent,
    ),
  );
}

/// Read only the exact rows referenced by a producer job from the caller's SQL
/// snapshot. A read failure is distinguishable from a missing reference.
Future<LegacyProducerInventory> readLegacyProducerRows(
  DatabaseExecutor db, {
  required Map<String, Object?> meta,
  required List<String> tables,
  required bool Function(String) knownMeta,
  required List<Map<String, Object?>>? leases,
  required bool Function(String) knownLease,
  void Function(LegacyRecoveryHistoryInput)? onMalformedRecovery,
}) async {
  final collectedSql = <String, Map<String, Object?>?>{};
  final failedReads = <String>{};
  for (final MapEntry(:key, :value) in meta.entries) {
    final job = _job.firstMatch(key);
    if (job?.end != key.length || job?[2] == null) continue;
    final row = _decode(value);
    if (row is! Map || !_text(row['journal_event_id'])) continue;
    try {
      final rows = await db.rawQuery(
        'SELECT $normalObservationColumns,j.eligible,j.personal_save_state,'
        'j.blocked_reason FROM source_journal j WHERE j.event_id=?',
        [row['journal_event_id']],
      );
      collectedSql[key] = rows.singleOrNull;
    } catch (_) {
      failedReads.add(key);
    }
  }
  final challenge = await _readLegacyChallenges(db, tables);
  if (challenge.recovery == _malformed) {
    onMalformedRecovery?.call(LegacyRecoveryHistoryInput.challengeQueue);
  }
  return classifyLegacyProducerRows(
    meta: meta,
    knownMeta: knownMeta,
    leases: leases,
    collectedSql: collectedSql,
    failedCollectedReads: failedReads,
    challengeRecovery: challenge.recovery,
    challengePending: challenge.pending,
    knownLease: knownLease,
    onMalformedRecovery: onMalformedRecovery,
  );
}

Future<List<Map<String, Object?>>?> readLegacyProducerLeases(
  DatabaseExecutor db,
) async {
  try {
    return await db.query('leases', columns: ['name', 'owner', 'until']);
  } on DatabaseException {
    return null;
  }
}

bool validLegacyAuthRefreshLease(Map<String, Object?> row) {
  final owner = row['owner'];
  return owner is String &&
      owner.startsWith('auth:') &&
      _matches(_uuid, owner.substring('auth:'.length)) &&
      _storedUtcMillis(row['until']);
}
