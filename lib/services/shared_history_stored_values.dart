part of 'shared_history_upload_obligations.dart';

void _requireStored(bool valid, String key) {
  if (!valid) throw FormatException('shared_history_$key');
}

bool _keys(Map row, Set<String> required, [Set<String> optional = const {}]) =>
    required.every(row.containsKey) &&
    row.keys.every((key) => required.contains(key) || optional.contains(key));

bool _matches(RegExp pattern, Object? value) =>
    value is String && pattern.hasMatch(value);
bool _uint(Object? value) => value is int && value >= 0;
bool _positive(Object? value) => value is int && value > 0;
bool _nullableText(Object? value) => value == null || _text(value);
bool _nullableTime(Object? value) =>
    value == null || validCaptureOriginUtc(value);

({String scope, Map<String, Object?> value}) _secureSlot(String raw) {
  final row = _object(raw);
  final scope = row['scope'], value = row['value'];
  if (!_keys(row, {'scope', 'value'}) ||
      scope is! String ||
      scope.isEmpty ||
      value is! Map<String, Object?>) {
    throw const FormatException('shared_history_secure_slot');
  }
  return (scope: scope, value: value);
}

bool _readSessionWait(String key, String raw) {
  final slot = _secureSlot(raw);
  final row = slot.value;
  final stage = row.containsKey('stage') ? row['stage'] : 1;
  final until = row['until_ms'];
  _requireStored(
    key == 'community_v3_session_wait_${v3Hash(slot.scope)}' &&
        _keys(row, {'until_ms'}, {'stage'}) &&
        stage is int &&
        _uint(until) &&
        (stage == 0
            ? until == 0
            : (stage == 1 || stage == 2) && _positive(until)),
    'session_wait',
  );
  return stage != 0;
}

void _readSessionRejection(String key, String raw) {
  final slot = _secureSlot(raw);
  _requireStored(
    _connectionId.hasMatch(slot.scope) &&
        key == 'community_v3_session_rejected_${v3Hash(slot.scope)}' &&
        _keys(slot.value, {'rejected'}) &&
        slot.value['rejected'] == true,
    'session_rejection',
  );
}

void _readStoredUploadSession(Map<String, Object?> row) {
  IssuedUploadSession.fromJson(row);
  _requireStored(
    _keys(
          row,
          {
            'protocol',
            'purpose',
            'session_id',
            'key_id',
            'account_id',
            'issued_at',
            'expires_at',
            'renew_after',
            'upload_scope',
            'policy_version',
            'policy_sha256',
          },
          {'_cache_read_at_ms'},
        ) &&
        row['protocol'] is int &&
        _keys(row['upload_scope'] as Map, IssuedUploadScope.keys.toSet()) &&
        (row['policy_sha256'] == null ||
            _matches(_digest, row['policy_sha256'])) &&
        (!row.containsKey('_cache_read_at_ms') ||
            _uint(row['_cache_read_at_ms'])),
    'upload_session',
  );
}

void _readAttestationPending(Map<String, Object?> row) {
  final request = row['request'], nonce = row['nonce'];
  _requireStored(
    _keys(row, {'request', 'nonce'}) &&
        request is Map &&
        _keys(request, {
          'protocol',
          'request_id',
          'attempt_id',
          'challenge_id',
          'provider',
          'integrity_token',
          'client_reported_device',
        }) &&
        request['protocol'] is int &&
        request['protocol'] == 3 &&
        request['provider'] == 'play_integrity' &&
        [
          'request_id',
          'attempt_id',
          'challenge_id',
        ].every((key) => _matches(_connectionId, request[key])) &&
        _boundedText(request['integrity_token'], 65536) &&
        _validAttestationDevice(request['client_reported_device']) &&
        nonce is Map &&
        _keys(nonce, {
          'protocol',
          'challenge_id',
          'nonce',
          'request_hash',
          'expires_at',
          'key_id',
          'key_fingerprint',
        }) &&
        nonce['protocol'] is int &&
        nonce['protocol'] == 3 &&
        nonce['challenge_id'] == request['challenge_id'] &&
        _matches(RegExp(r'^[A-Za-z0-9_-]{43}$'), nonce['request_hash']) &&
        _matches(_digest, nonce['key_fingerprint']) &&
        _boundedText(nonce['nonce'], 128) &&
        validCaptureOriginUtc(nonce['expires_at']) &&
        _matches(_connectionId, nonce['key_id']),
    'attestation_pending',
  );
}

bool _boundedText(Object? value, int limit) =>
    value is String && value.isNotEmpty && value.runes.length <= limit;

bool _validAttestationDevice(Object? value) {
  const text = {
    'manufacturer': 120,
    'model': 120,
    'android_release': 40,
    'security_patch': 40,
  };
  return value is Map &&
      _keys(value, {...text.keys, 'sdk'}) &&
      text.entries.every(
        (entry) =>
            value[entry.key] == null ||
            _boundedText(value[entry.key], entry.value),
      ) &&
      (value['sdk'] == null ||
          value['sdk'] is int &&
              (value['sdk'] as int) >= 1 &&
              (value['sdk'] as int) <= 1000);
}

bool _validStoredNotice(Map<String, Object?> row) =>
    _keys(row, {'level', 'message', 'min_version', 'url'}, {'deadline'}) &&
    ClientNotice.valid(row) &&
    _keys(row['min_version'] as Map, {}, {'mobile', 'pc'}) &&
    _keys(row['url'] as Map, {}, {'mobile', 'pc'}) &&
    _nullableTime(row['deadline']);

final _decimal = RegExp(r'^(0|[1-9][0-9]*)$');

bool _counter(String raw, {int min = 0}) =>
    _decimal.hasMatch(raw) && (int.tryParse(raw) ?? -1) >= min;

void _readStoreMeta(String key, String raw, {required String? database}) {
  final bool valid;
  if (parseCloudAvailabilityMetaKey(key) != null) {
    valid = isValidCloudAvailabilityMetaValue(key, raw);
  } else if (key.startsWith(pcImportCurrentMetaPrefix)) {
    valid = validPcImportCurrentMeta(key, raw);
  } else {
    valid = switch (key) {
      // 일시 운영 상태(가용성 캐시·백필 속도·일시정지·마지막 상태 확인 시각).
      // 형식이 맞으면 중립(idle), 손상이면 unknown 이다.
      'last_status_work_at' => validLastStatusWorkAt(raw),
      'raw_backfill_pace' ||
      'raw_backfill_progress_call' => validRawBackfillProgressMeta(key, raw),
      'upload_pause' => validUploadPauseMeta(raw),
      'db_incarnation' ||
      'local_dataset_id' ||
      'legacy_db_instance' => _connectionId.hasMatch(raw),
      'next_revision' => _counter(raw, min: 1),
      'work_generation' ||
      'source_generation' ||
      'access_denial_revision_v1' => _counter(raw),
      'dataset_history' => true, // _readDatasetLineage checked every row.
      'creation_receipt' => _creationReceipt(raw, database),
      'progress_report.last' => _progressLast(_object(raw)),
      'progress_report.maintenance' => _progressMaintenance(_object(raw)),
      'progress_report.result' => _progressResult(_object(raw)),
      // These are checked against the schema and context before reading jobs.
      'schema_version' => _counter(raw, min: 1),
      'manifest_scope' => true,
      rawBackfillUnstickKey => raw == rawBackfillUnstickVersion,
      // No supported writer produces control_creation_v1, raw_contract_scope,
      // or legacy_outbox_schema_v1.
      _ => false,
    };
  }
  _requireStored(valid, 'store_meta');
}

Set<String> _readDatasetLineage(Map<String, String> meta) {
  final current = meta['local_dataset_id'];
  final raw = meta['dataset_history'];
  final history = raw == null ? const [] : jsonDecode(raw);
  if (history is! List || (history.isNotEmpty && current == null)) {
    throw const FormatException('shared_history_dataset_history');
  }
  final ids = <String>{?current};
  for (final row in history) {
    if (row is! Map ||
        !_keys(row, {'dataset_id', 'reason', 'rotated_at'}) ||
        (row['dataset_id'] != null &&
            !_matches(_connectionId, row['dataset_id'])) ||
        !_text(row['reason']) ||
        !validCaptureOriginUtc(row['rotated_at'])) {
      throw const FormatException('shared_history_dataset_history');
    }
    if (row['dataset_id'] case final String previous) ids.add(previous);
  }
  return ids;
}

bool _creationReceipt(String raw, String? database) {
  final row = _object(raw);
  final receipt = CommunityCreationReceipt.parse(raw);
  if (row['v'] is! int ||
      receipt == null ||
      !validCaptureOriginUtc(receipt.createdAt)) {
    return false;
  }
  return row['v'] == 1
      ? _keys(row, {'v', 'creator', 'operation', 'created_at'})
      : database != null &&
            receipt.dbUuid == database &&
            receipt.logicalStore != null &&
            receipt.logicalStore!.startsWith('/') &&
            receipt.logicalStore!.endsWith('/community.db') &&
            !receipt.logicalStore!.contains('/../') &&
            !receipt.logicalStore!.contains('/./') &&
            _matches(_connectionId, receipt.dbUuid) &&
            _matches(_connectionId, receipt.creationOperationId) &&
            _matches(_connectionId, receipt.installationId) &&
            const {'PREPARED', 'activated'}.contains(receipt.phase) &&
            receipt.revision == 1 &&
            receipt.activation == null;
}

void _readCaptureOrigin(String raw, String? database, Set<String> datasets) {
  final origin = LocalCaptureOrigin.parseStored(raw);
  _requireStored(
    origin.kind != LocalCaptureOriginKind.unavailable &&
        (!origin.isKnownGrant ||
            datasets.contains(origin.localDatasetId) &&
                (origin.dbIncarnation == null ||
                    origin.dbIncarnation == database) &&
                (origin.contributorFingerprint == null ||
                    origin.contributorFingerprint ==
                        normalContributor(origin.ownerId!)) &&
                (origin.connectionId == null) == (origin.writerEpoch == null)),
    'capture_origin_binding',
  );
}

final _lastKstDayMs = DateTime.utc(9999, 12, 31, 14, 59, 59, 999)
    .millisecondsSinceEpoch;

bool _progressLast(Map row) {
  if (!_keys(row, {'attempt_at'}, {'sent_at', 'key', 'day', 'state'}) ||
      !_uint(row['attempt_at'])) {
    return false;
  }
  if (row.length == 1) return true;
  final sent = row['sent_at'], key = row['key'];
  if (sent is! int || sent < 0 || sent > _lastKstDayMs || key is! String) {
    return false;
  }
  final parts = key.split('|');
  return parts.length == 7 &&
      parts.first == row['state'] &&
      ['true', 'false', 'null'].contains(parts[4]) &&
      ['true', 'false', 'null'].contains(parts[5]) &&
      ['true', 'false', 'null'].contains(parts[6]) &&
      row['day'] ==
          ReportEnv.kstDate(
        DateTime.fromMillisecondsSinceEpoch(sent, isUtc: true),
          ) &&
      const {
        'waiting_optimize',
        'listing',
        'filling',
        'uploading',
        'holds',
        'paused',
        'done',
        'none',
      }.contains(row['state']);
}

bool _progressMaintenance(Map row) =>
    _keys(row, {'at', 'resume_at', 'pause_message', 'retry_after_s'}) &&
    validCaptureOriginUtc(row['at']) &&
    _nullableTime(row['resume_at']) &&
    (row['pause_message'] == null ||
        row['pause_message'] is String &&
            (row['pause_message'] as String).trim().isNotEmpty &&
            (row['pause_message'] as String).length <= 500) &&
    (row['retry_after_s'] == null ||
        _uint(row['retry_after_s']) && (row['retry_after_s'] as int) <= 86400);

bool _progressResult(Map row) =>
    _keys(row, {'at', 'status', 'detail'}) &&
    _uint(row['at']) &&
    switch (row['status']) {
      'sent' => row['detail'] == '200',
      'maintenance' => row['detail'] == '503',
      'failed' =>
        const {'network', 'timeout'}.contains(row['detail']) ||
            _matches(RegExp(r'^[1-5][0-9]{2}$'), row['detail']),
      'skipped' => const {
        'no_connection',
        'rate_60s',
        'same_state',
        'not_active',
        'periodic_10m',
        'active_uses_periodic',
        'daily_done',
        'unconfigured',
        'no_version',
        'schema_invalid',
        'too_large',
        'no_token',
      }.contains(row['detail']),
      _ => false,
    };

bool _validJobDetails(Map row) =>
    (!row.containsKey('created_reason') ||
        ShareUploadStartReason.values.any(
          (reason) =>
              reason != ShareUploadStartReason.resume &&
              reason.name == row['created_reason'],
        )) &&
    (row['next_retry_ms'] == null || _uint(row['next_retry_ms'])) &&
    (row['token'] == null || _matches(_connectionId, row['token'])) &&
    (row['wait_reason'] == null ||
        ShareUploadWaitReason.values.any(
          (reason) => reason.name == row['wait_reason'],
        )) &&
    _consistentJobState(row);

bool _consistentJobState(Map row) {
  final complete = row['collection_complete'] == true;
  final paused = row['paused'] == true;
  final hasToken = row['token'] != null;
  final timer = row['next_retry_ms'];
  return switch (row['phase']) {
    'queued' => !complete && !paused && !hasToken,
    'collecting' =>
      !complete && !paused && hasToken && _positive(row['generation']),
    'waiting' => !complete && !paused && !hasToken && timer != null,
    'paused' => !complete && paused && !hasToken && timer == null,
    'confirming' || 'complete' =>
      complete && !paused && !hasToken && timer == null,
    _ => false,
  };
}

void _readCollectionCheckpoint(String source, String raw) {
  final row = _object(raw);
  _requireStored(
    _keys(row, {
          'source_id',
          'journal_event_id',
          'journal_revision',
          'eligible',
          'raw_ready',
          'raw_sha256',
          'supplement_sha256',
          'saved_at',
        }) &&
        row['source_id'] == source &&
        _text(row['journal_event_id']) &&
        _positive(row['journal_revision']) &&
        row['eligible'] is bool &&
        row['raw_ready'] is bool &&
        (row['raw_sha256'] == null || _matches(_digest, row['raw_sha256'])) &&
        (row['supplement_sha256'] == null ||
            _matches(_digest, row['supplement_sha256'])) &&
        (row['raw_ready'] == true) ==
            (row['raw_sha256'] != null && row['supplement_sha256'] != null) &&
        validCaptureOriginUtc(row['saved_at']),
    'job_checkpoint',
  );
}

void _readPendingMeta(String key, String value) {
  final valid = switch (key) {
    'raw_login_manual' => value == '1',
    'raw_login_pauses' => _counter(value, min: 1),
    'raw_backfill_retry' => value == 'true',
    'revoke_pending' => _withdrawal(_object(value)),
    'writer_reconnect_pending_v1' => _reconnect(_object(value)),
    'official_account_change_shared_scope_v1' => _officialFence(_object(value)),
    _ =>
      _connectionId.hasMatch(key.substring('deletion_pending:'.length)) &&
          _deletion(_object(value)),
  };
  _requireStored(valid, 'pending_meta');
}

bool _withdrawal(Map row) =>
    _keys(
      row,
      {'grant_id', 'account', 'attempts', 'next_attempt_at'},
      {'kakao_id', 'session_connected_at', 'display_name'},
    ) &&
    _nullableText(row['grant_id']) &&
    _matches(_fingerprint, row['account']) &&
    _nullableText(row['kakao_id']) &&
    _nullableTime(row['session_connected_at']) &&
    (row['display_name'] == null || row['display_name'] is String) &&
    _uint(row['attempts']) &&
    _nonnegativeNumber(row['next_attempt_at']);

bool _nonnegativeNumber(Object? value) =>
    value is num && value.isFinite && value >= 0;

bool _reconnect(Map row) =>
    _keys(row, {'fingerprint', 'dataset', 'connection', 'grant', 'local'}) &&
    _matches(_fingerprint, row['fingerprint']) &&
    _matches(_digest, row['dataset']) &&
    _matches(_connectionId, row['connection']) &&
    _matches(_connectionId, row['local']) &&
    _text(row['grant']);

bool _officialFence(Map row) =>
    _keys(row, {
      'v',
      'change_id',
      'target_digest',
      'remote_disposition',
      'remote_scopes',
      'external_stamp',
      'fenced_sql_stamp',
    }) &&
    row['v'] is int &&
    row['v'] == 1 &&
    _matches(_connectionId, row['change_id']) &&
    [
      'target_digest',
      'external_stamp',
      'fenced_sql_stamp',
    ].every((key) => _matches(_digest, row[key])) &&
    const {
      'not_applicable',
      'pending',
      'confirmed',
    }.contains(row['remote_disposition']) &&
    row['remote_scopes'] is List &&
    (row['remote_scopes'] as List).every(
      (scope) =>
          scope is Map &&
          _keys(scope, {'owner', 'namespace', 'context', 'history'}) &&
          _nullableText(scope['owner']) &&
          _nullableText(scope['namespace']) &&
          (scope['context'] == null || _officialContext(scope['context'])) &&
          scope['history'] is List &&
          (scope['history'] as List).every(
            (item) =>
                item is Map &&
                _keys(item, {'account', 'member', 'grant', 'dataset'}) &&
                _matches(_fingerprint, item['account']) &&
                _nullableText(item['member']) &&
                _nullableText(item['grant']) &&
                (item['dataset'] == null || _matches(_digest, item['dataset'])),
          ),
    );

bool _officialContext(Object? value) =>
    value is Map &&
    _keys(value, {
      'id',
      'state',
      'verified_at',
      'inactive_reason',
      ...contextFields,
    }) &&
    value['id'] is int &&
    value['id'] == 1 &&
    (value['state'] == 'active'
        ? _captureBinding(value, full: true)
        : value['state'] == 'inactive' &&
              value['inactive_reason'] is String &&
              _nullableTime(value['verified_at']) &&
              contextFields.every(
                (key) =>
                    value[key] == null ||
                    (key == 'writer_epoch'
                        ? _positive(value[key])
                        : _text(value[key])),
              ));

bool _deletion(Map row) {
  final scope = row['scope'];
  final requestBoundary = row['request_rowid'];
  final throughBoundary = row['through_rowid'];
  return _keys(
        row,
        {'state', 'at'},
        {'scope', 'request_rowid', 'through_rowid'},
      ) &&
      const {'prepared', 'confirmed'}.contains(row['state']) &&
      validCaptureOriginUtc(row['at']) &&
      row.containsKey('request_rowid') == row.containsKey('scope') &&
      (!row.containsKey('request_rowid') || _uint(requestBoundary)) &&
      (!row.containsKey('through_rowid') ||
          row['state'] == 'confirmed' &&
              throughBoundary is int &&
              throughBoundary >= (requestBoundary as int? ?? 0)) &&
      (scope == null && !row.containsKey('scope') ||
          scope is Map &&
              scope.isNotEmpty &&
              _keys(scope, {}, {
                'contributor_fingerprint',
                'dataset_key',
                'consent_grant_id',
                'connection_id',
              }) &&
              scope.entries.every(
                (entry) => switch (entry.key) {
                  'contributor_fingerprint' => _matches(
                    _fingerprint,
                    entry.value,
                  ),
                  'dataset_key' => _matches(_digest, entry.value),
                  'connection_id' => _matches(_connectionId, entry.value),
                  _ => _text(entry.value),
                },
              ));
}

void _readBackfillMarker(Map marker) {
  _requireStored(
    _keys(
          marker,
          {
            'contract',
            'local_dataset_id',
            'dataset_key',
            'contributor_fingerprint',
            'connection_id',
            'consent_grant_id',
            'writer_epoch',
            'parser_target',
            'run_id',
            'phase',
            'state',
            'listing_complete',
            'run_started_at',
            'cursor',
            'failures',
            'transient_failures',
            'updated_at',
            'next_attempt_at',
            'stats',
            'failure_counts',
            'holds',
          },
          {'reason', 'notice', 'official_failure_kind', 'campaign_generation'},
        ) &&
        marker['contract'] == 'v2' &&
        _matches(_connectionId, marker['local_dataset_id']) &&
        _matches(_digest, marker['dataset_key']) &&
        _matches(_fingerprint, marker['contributor_fingerprint']) &&
        _matches(_connectionId, marker['connection_id']) &&
        _text(marker['consent_grant_id']) &&
        _positive(marker['writer_epoch']) &&
        _matches(RegExp(r'^mobile-parser-[0-9]+$'), marker['parser_target']) &&
        _matches(RegExp(r'^[0-9]+-[0-9]+$'), marker['run_id']) &&
        const {'listing', 'filling', 'uploading'}.contains(marker['phase']) &&
        marker['listing_complete'] is bool &&
        [
          'run_started_at',
          'cursor',
          'failures',
          'transient_failures',
          'updated_at',
        ].every((key) => _uint(marker[key])) &&
        _nonnegativeNumber(marker['next_attempt_at']) &&
        _countMap(marker['stats']) &&
        _keys(marker['stats'] as Map, {
          'total',
          'raw_unavailable',
          'available',
          'sent',
          'filled',
          'unfilled',
          'missing_reports',
          'holds',
          'pending',
          'queued',
        }) &&
        _countMap(marker['failure_counts']) &&
        _uint(marker['holds']) &&
        _nullableText(marker['reason']) &&
        _nullableText(marker['notice']) &&
        _nullableText(marker['official_failure_kind']) &&
        (marker['campaign_generation'] == null ||
            _uint(marker['campaign_generation'])),
    'backfill_marker',
  );
  // The publish writer derives both copies of holds and all counts from
  // one summary. The stored snapshot may precede later independent item writes.
  final counts = (marker['stats'] as Map).cast<String, int>();
  final unavailable = counts['raw_unavailable']!;
  final total = counts['total']!, available = counts['available']!;
  final sent = counts['sent']!, holds = counts['holds']!;
  final phase = marker['phase'];
  final listed = marker['listing_complete'] == true;
  final state = marker['state'];
  _requireStored(
    marker['holds'] == holds &&
        unavailable <= total &&
        available == total - unavailable &&
        sent <= available &&
        listed == (phase != 'listing') &&
        switch (state) {
          'done' =>
            phase == 'uploading' &&
                holds == 0 &&
                counts['pending'] == 0 &&
                counts['queued'] == 0 &&
                sent == total &&
                (marker['failure_counts'] as Map).isEmpty,
          'listing' || 'filling' || 'uploading' => state == phase,
          'holds' => phase == 'uploading' && holds > 0,
          'waiting_optimize' || 'paused' => true,
          _ => false,
        },
    'backfill_summary',
  );
}

bool _countMap(Object? value) =>
    value is Map &&
    value.entries.every((entry) => _text(entry.key) && _uint(entry.value));

void _readIngestStatus(String raw) {
  final row = _object(raw);
  final consent = row['consent'], ingest = row['ingest'];
  _requireStored(
    _keys(row, {'consent', 'ingest'}, {'ownership_block_version'}) &&
        (!row.containsKey('ownership_block_version') ||
            row['ownership_block_version'] is int &&
                row['ownership_block_version'] == 1) &&
        consent is Map &&
        _keys(consent, {'state', 'grant_id', 'policy_version'}) &&
        const {
          null,
          'none',
          'active',
          'revoked',
          'outdated',
        }.contains(consent['state']) &&
        _nullableText(consent['grant_id']) &&
        _nullableText(consent['policy_version']) &&
        _consistentIngestConsent(consent) &&
        ingest is Map &&
        _keys(ingest, {'contracts', 'raw_policy_version'}) &&
        _nullableText(ingest['raw_policy_version']) &&
        (ingest['contracts'] == null ||
            ingest['contracts'] is List &&
                (ingest['contracts'] as List).every(_positive)),
    'ingest_cache',
  );
}

bool _consistentIngestConsent(Map consent) {
  final hasGrant = consent['grant_id'] != null;
  final hasPolicy = consent['policy_version'] != null;
  return switch (consent['state']) {
    'active' || 'outdated' => hasGrant && hasPolicy,
    'none' || 'revoked' || null => !hasGrant && !hasPolicy,
    _ => false,
  };
}

bool _captureBinding(Map row, {required bool full}) {
  const binding = {
    'contributor_fingerprint',
    'dataset_key',
    'connection_id',
    'writer_epoch',
    'consent_grant_id',
  };
  final columns = {
    'id',
    'state',
    'verified_at',
    'inactive_reason',
    ...contextFields,
  };
  return (full ? _keys(row, columns) : _keys(row, binding, columns)) &&
      _matches(_fingerprint, row['contributor_fingerprint']) &&
      _matches(_digest, row['dataset_key']) &&
      _matches(_connectionId, row['connection_id']) &&
      _positive(row['writer_epoch']) &&
      _text(row['consent_grant_id']) &&
      (!row.containsKey('id') || row['id'] is int && row['id'] == 1) &&
      (!row.containsKey('state') ||
          (row['state'] == 'active' && row['inactive_reason'] == null) ||
          (row['state'] == 'inactive' && _text(row['inactive_reason']))) &&
      (!row.containsKey('verified_at') ||
          validCaptureOriginUtc(row['verified_at'])) &&
      _nullableText(row['policy_version']) &&
      (row['consent_text_sha256'] == null ||
          _matches(_digest, row['consent_text_sha256'])) &&
      _nullableText(row['source_app']) &&
      const {null, 'standalone', 'client'}.contains(row['source_mode']) &&
      _nullableText(row['inactive_reason']);
}

void _readOfflineCapture(String raw, Set<String> datasets) {
  final row = _object(raw);
  final context = row['context'], reason = row['blocked_reason'];
  _requireStored(
    _keys(row, {
          'account',
          'dataset_key',
          'local_dataset_id',
          'context',
          'blocked_reason',
        }) &&
        _matches(_fingerprint, row['account']) &&
        _matches(_connectionId, row['local_dataset_id']) &&
        datasets.contains(row['local_dataset_id']) &&
        _matches(_digest, row['dataset_key']) &&
        (context == null
            ? const {'consent_denied', 'consent_unknown'}.contains(reason)
            : context is Map &&
                  reason == null &&
                  _captureBinding(context, full: true) &&
                  context['contributor_fingerprint'] == row['account'] &&
                  context['dataset_key'] == row['dataset_key']),
    'offline_scope',
  );
}
