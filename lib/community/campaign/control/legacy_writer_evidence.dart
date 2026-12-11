part of 'legacy_producer_inventory.dart';

// These records outlive the writers that created them. A recognized shape
// contributes evidence to its consumer's policy, including when it is corrupt.
enum _WriterKind { neutral, journal, receipt, access, recovery, pending }

typedef LegacyWriterEvidence = ({
  RecoveryIntakeReadStatus journal,
  RecoveryIntakeReadStatus receipt,
  RecoveryIntakeReadStatus access,
  RecoveryIntakeReadStatus recovery,
  RecoveryIntakeReadStatus pending,
  RecoveryIntakeReadStatus neutral,
});

const _unreadableWriters = (
  journal: _unreadable,
  receipt: _unreadable,
  access: _unreadable,
  recovery: _unreadable,
  pending: _unreadable,
  neutral: _unreadable,
);

const legacyChallengeTable = 'v3_challenge_queue';
const legacyMigrationStagingTables = {'upload_runs_v2', 'upload_runs_v5'};
final _accountUuid = RegExp(
  r'^[a-f0-9]{8}-[a-f0-9]{4}-[1-5][a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
);
final _shortDigest = RegExp(r'^[a-f0-9]{32}$');
final _unlinkScope = RegExp(r'^[a-f0-9]{16}$');
final _activation = RegExp(r'^v3_activation:([^/]+)/([^/]+)$');
final _passId = RegExp(r'^([a-f0-9]{32})#[1-9][0-9]*$');
final _decimal = RegExp(r'^(0|[1-9][0-9]*)$');
const _receiptPrefix = 'official_account_change_receipt:';

_WriterKind? _writerKind(String key) => switch (key) {
  'last_status_work_at' => _WriterKind.neutral,
  reconfirmationKey => _WriterKind.receipt,
  'capture_preparation_failure_v1' ||
  'community_auth_transition_pending' => _WriterKind.pending,
  firstShareConfirmationKey ||
  'kakao_unlink_asked' ||
  'kakao_unlink_retry_at' => _WriterKind.access,
  'community_auth_generation' => _WriterKind.recovery,
  _
      when key.startsWith('v3_activation:') ||
          key.startsWith('ccjobx:') ||
          key.startsWith('ccpass:') ||
          key.startsWith('ccpassk:') ||
          key.startsWith('ccjobp:') ||
          key.startsWith('ccrate:') =>
    _WriterKind.journal,
  _ when key.startsWith(_receiptPrefix) => _WriterKind.receipt,
  _ => null,
};

bool isClassifiedLegacyWriterMeta(String key) => _writerKind(key) != null;

RecoveryIntakeReadStatus combineLegacyReads(
  Iterable<RecoveryIntakeReadStatus> statuses,
) {
  final states = statuses.toSet();
  for (final status in [_malformed, _unreadable, _present]) {
    if (states.contains(status)) return status;
  }
  return _absent;
}

bool _positive(Object? value) => value is int && value > 0;
bool _version(Map row, int expected) => row['v'] is int && row['v'] == expected;
bool _decimalNumber(Object? value, {bool positive = false}) =>
    _matches(positive ? _positiveDecimal : _decimal, value) &&
    int.tryParse(value as String) != null;

String _ownerFingerprint(String owner) => sha256
    .convert(utf8.encode('sr-community-account|v1|$owner'))
    .toString()
    .substring(0, 32);

// CommunityStore.isoUtc always writes three fractional digits.
bool _storedUtcMillis(Object? value) =>
    value is String && value.length == 24 && validCaptureOriginUtc(value);

bool _validActivation(String key, Object? raw) {
  final scope = _activation.firstMatch(key);
  final row = _decode(raw);
  return scope != null &&
      scope.end == key.length &&
      _matches(_accountUuid, scope[1]) &&
      _matches(_sha, scope[2]) &&
      row is Map &&
      _keys(row, {'since'}, {'contributor_fingerprint'}) &&
      _storedUtcMillis(row['since']) &&
      (!row.containsKey('contributor_fingerprint') ||
          row['contributor_fingerprint'] == _ownerFingerprint(scope[1]!));
}

const _contextText = {
  'contributor_fingerprint',
  'connection_id',
  'dataset_key',
  'consent_grant_id',
  'policy_version',
  'consent_text_sha256',
  'source_app',
  'source_mode',
};
const _receiptContextKeys = {
  'id',
  'state',
  'writer_epoch',
  'verified_at',
  'inactive_reason',
  ..._contextText,
};

bool _receiptContext(Object? value) {
  if (value == null) return true;
  if (value is! Map ||
      !_keys(value, _receiptContextKeys) ||
      value['id'] is! int ||
      value['id'] != 1 ||
      !const {'active', 'inactive'}.contains(value['state']) ||
      !_contextText.every((k) => value[k] == null || _text(value[k])) ||
      (value['writer_epoch'] != null && !_positive(value['writer_epoch'])) ||
      (value['verified_at'] != null &&
          !_storedUtcMillis(value['verified_at'])) ||
      (value['inactive_reason'] != null && !_text(value['inactive_reason']))) {
    return false;
  }
  return value['state'] != 'active' ||
      (value['inactive_reason'] == null &&
          _storedUtcMillis(value['verified_at']) &&
          _matches(_shortDigest, value['contributor_fingerprint']) &&
          _matches(_sha, value['dataset_key']) &&
          _text(value['connection_id']) &&
          _text(value['consent_grant_id']) &&
          _positive(value['writer_epoch']));
}

bool validLegacyOfficialChangeReceipt(String key, Object? raw) {
  if (!key.startsWith(_receiptPrefix)) return false;
  final id = key.substring(_receiptPrefix.length);
  final row = _decode(raw);
  if (!_matches(_uuid, id) ||
      row is! Map ||
      !_keys(row, {'v', 'operation_id', 'owner', 'generation', 'effects'}) ||
      !_version(row, 1) ||
      row['operation_id'] != id ||
      !_matches(_uuid, row['owner']) ||
      !_decimalNumber(row['generation']) ||
      row['effects'] is! List) {
    return false;
  }
  final effects = row['effects'] as List;
  final order = effects.map((e) => e is Map ? e['effect'] : null).join(',');
  if (!const {
    'deactivated',
    'deactivated,connection_cleared',
    'deactivated,dataset_rotated',
    'deactivated,deactivated,dataset_rotated',
    'deactivated,connection_cleared,deactivated,dataset_rotated',
  }.contains(order)) {
    return false;
  }

  Object? priorAfter;
  Object? priorDataset;
  for (final (index, value) in effects.indexed) {
    if (value is! Map ||
        !_keys(value, {
          'effect',
          'before',
          'after',
          'before_dataset',
          'after_dataset',
        })) {
      return false;
    }
    final before = value['before'];
    final after = value['after'];
    final from = value['before_dataset'];
    final to = value['after_dataset'];
    if (!_receiptContext(before) ||
        !_receiptContext(after) ||
        !(from == '' || _matches(_uuid, from)) ||
        !(to == '' || _matches(_uuid, to)) ||
        (index != 0 &&
            (!mapEquals(before as Map?, priorAfter as Map?) ||
                from != priorDataset))) {
      return false;
    }
    if (value['effect'] == 'deactivated') {
      final expected = {
        for (final field in _receiptContextKeys)
          field: (before as Map?)?[field],
        'id': 1,
        'state': 'inactive',
        'inactive_reason': 'official_account_change',
      };
      if (!mapEquals(expected, after as Map?) || from != to) return false;
    } else if (!mapEquals(before as Map?, after as Map?) ||
        (value['effect'] == 'dataset_rotated'
            ? !_matches(_uuid, to) || from == to
            : from != to)) {
      return false;
    }
    priorAfter = after;
    priorDataset = to;
  }
  return true;
}

bool _validCatchupPass(String id, Map row) {
  final binding = row['binding'];
  final run = row['run'];
  if (!_keys(
        row,
        {
          'v',
          'ver',
          'binding',
          'job',
          'phase',
          'cursor',
          'count',
          'rebind_done',
          'created_at',
        },
        {'run', 'attempt_seq', 'handoff'},
      ) ||
      !_version(row, 3) ||
      !_positive(row['ver']) ||
      binding is! Map ||
      !_keys(binding, {
        'owner_id',
        'fp',
        'dataset',
        'local',
        'connection',
        'epoch',
        'grant',
      }) ||
      !_matches(_accountUuid, binding['owner_id']) ||
      binding['fp'] != _ownerFingerprint(binding['owner_id'] as String) ||
      !_matches(_sha, binding['dataset']) ||
      !_matches(_uuid, binding['local']) ||
      !_text(binding['connection']) ||
      !_positive(binding['epoch']) ||
      !_text(binding['grant']) ||
      row['job'] !=
          'consent_catchup:${binding['fp']}:${binding['grant']}:${binding['dataset']}' ||
      !const {
        'rebinding',
        'rebound',
        'handed',
        'done',
        'superseded',
      }.contains(row['phase']) ||
      row['cursor'] is! String ||
      !_unsigned(row['count']) ||
      row['rebind_done'] is! bool ||
      !_storedUtcMillis(row['created_at']) ||
      (row.containsKey('attempt_seq') && !_positive(row['attempt_seq'])) ||
      (row.containsKey('handoff') &&
          !const {
            'campaign_certified',
            'campaign_already_complete',
          }.contains(row['handoff']))) {
    return false;
  }
  final base = _digest(
    [
      for (final key in [
        'owner_id',
        'fp',
        'dataset',
        'local',
        'connection',
        'epoch',
        'grant',
      ])
        binding[key],
    ].join('␟'),
  ).substring(0, 32);
  return _passId.firstMatch(id)?[1] == base &&
      (!row.containsKey('run') ||
          (run is Map &&
              _keys(run, {'a', 'd', 'l', 'g'}) &&
              run['a'] == binding['owner_id'] &&
              run['d'] == binding['dataset'] &&
              run['l'] == binding['local'] &&
              _positive(run['g'])));
}

String _digest(String text) => sha256.convert(utf8.encode(text)).toString();

bool _validOldCatchup(String key, Object? raw, Map<String, Object?> meta) {
  final split = key.indexOf(':');
  final family = key.substring(0, split);
  final suffix = key.substring(split + 1);
  final row = _decode(raw);
  switch (family) {
    case 'ccjobx':
      return _matches(_shortDigest, suffix) &&
          row is Map &&
          _keys(row, {'v', 'ver', 'state', 'by', 'at'}) &&
          _version(row, 3) &&
          row['ver'] is int &&
          row['ver'] == 1 &&
          row['state'] == 'superseded_by_grant' &&
          row['by'] == 'newer_grant' &&
          _storedUtcMillis(row['at']);
    case 'ccpass':
      return _matches(_passId, suffix) &&
          raw is String &&
          utf8.encode(raw).length <= 4096 &&
          row is Map &&
          _validCatchupPass(suffix, row);
    case 'ccpassk':
      return _matches(_shortDigest, suffix) &&
          _decimalNumber(raw, positive: true) &&
          meta.containsKey('ccpass:$suffix#$raw');
    case 'ccjobp':
      return _matches(_shortDigest, suffix) &&
          row is List &&
          row.isNotEmpty &&
          row.length <= 32 &&
          row.toSet().length == row.length &&
          row.every((id) {
            if (!_matches(_passId, id)) return false;
            final pass = _decode(meta['ccpass:$id']);
            final job = pass is Map ? pass['job'] : null;
            return job is String && _digest(job).substring(0, 32) == suffix;
          });
    case 'ccrate':
      return _matches(_sha, suffix) &&
          row is Map &&
          _keys(row, {'rolls'}, {'due'}) &&
          row['rolls'] is List &&
          (row['rolls'] as List).isNotEmpty &&
          (row['rolls'] as List).every(_unsigned) &&
          (!row.containsKey('due') || _positive(row['due']));
    default:
      return false;
  }
}

/// `v3_activation:<owner>/<dataset>` 저장값(완료된 활성화 스탬프) 검증(정본).
bool validV3ActivationMeta(String key, Object? raw) =>
    _validActivation(key, raw);

/// `ccjobx:`·`ccpass:`·`ccpassk:`·`ccjobp:`·`ccrate:` 저장값 검증(정본).
bool validOldCatchupMeta(
  String key,
  Object? raw,
  Map<String, Object?> meta,
) => _validOldCatchup(key, raw, meta);

/// 유효한 `ccpass:` 값이 아직 끝나지 않은 단계(`rebinding`/`rebound`/`handed`)인가.
/// `done`·`superseded` 는 완료라 false.
bool isOldCatchupPassPending(Object? raw) {
  final row = _decode(raw);
  return row is Map &&
      const {'rebinding', 'rebound', 'handed'}.contains(row['phase']);
}

bool _validWriterMeta(String key, Object? raw, Map<String, Object?> meta) {
  switch (key) {
    case firstShareConfirmationKey:
      if (raw is! String) return false;
      try {
        final confirmation = FirstShareConfirmation.parse(raw);
        return _matches(_uuid, confirmation.id);
      } on FormatException {
        return false;
      }
    case 'last_status_work_at':
      return validCaptureOriginUtc(raw) &&
          DateTime.parse(raw as String).toIso8601String() == raw;
    case 'capture_preparation_failure_v1':
      final row = _decode(raw);
      return row is Map &&
          _keys(row, {'code', 'at'}) &&
          const {
            'capture_dataset_move_absent',
            'capture_dataset_move_mismatch',
          }.contains(row['code']) &&
          _storedUtcMillis(row['at']);
    case 'kakao_unlink_asked':
      final row = _decode(raw);
      return row is Map &&
          _keys(row, {'scope', 'at'}) &&
          _matches(_unlinkScope, row['scope']) &&
          _unsigned(row['at']);
    case 'kakao_unlink_retry_at':
      return _decimalNumber(raw, positive: true) &&
          int.parse(raw as String) <= 8640000000000000;
    case 'community_auth_generation':
      return _decimalNumber(raw, positive: true) &&
          int.parse(raw as String) <= 9007199254740991;
    case 'community_auth_transition_pending':
      final row = _decode(raw);
      return row is Map &&
          _keys(row, {'v', 'id', 'generation'}) &&
          _version(row, 1) &&
          _matches(_uuid, row['id']) &&
          _decimalNumber(row['generation'], positive: true) &&
          row['generation'] == meta['community_auth_generation'];
  }
  if (key == reconfirmationKey) {
    try {
      final record = ReconfirmationRecord.parse(raw);
      final key = '$reconfirmationReceiptPrefix${record.original['operation_id']}';
      final fence = meta[reconfirmationFenceKey];
      final receipt = meta[key];
      return fence is String && receipt is String &&
          meta.keys.where((key) => key.startsWith(reconfirmationReceiptPrefix)).length == 1 &&
          validLegacyOfficialChangeReceipt(key, receipt) &&
          record.matchesOriginal(fence, key, receipt);
    } on FormatException {
      return false;
    }
  }
  if (key.startsWith(_receiptPrefix)) return validLegacyOfficialChangeReceipt(key, raw);
  if (key.startsWith('v3_activation:')) return _validActivation(key, raw);
  return _validOldCatchup(key, raw, meta);
}

bool isLegacyWriterSecureKey(String key) => const {
  'community_kakao_unlink_probe_v1',
  'community_writer_registration_block_v1',
}.contains(key);

RecoveryIntakeReadStatus readLegacyWriterSecure(Map<String, String> values) {
  final block = values['community_writer_registration_block_v1'];
  if (block != null && !_matches(_sha, block)) return _malformed;
  final probe = values['community_kakao_unlink_probe_v1'];
  if (probe == null) return block == null ? _absent : _present;
  final row = _decode(probe);
  if (row is! Map ||
      !_keys(
        row,
        {'v', 'user_id', 'stage'},
        {'login_instance', 'access_token'},
      ) ||
      !_version(row, 1) ||
      !_matches(_accountUuid, row['user_id']) ||
      (row.containsKey('login_instance') &&
          !_matches(_uuid, row['login_instance']))) {
    return _malformed;
  }
  return switch (row['stage']) {
    'ask' when _text(row['access_token']) => _present,
    'confirmed' || 'notice' when !row.containsKey('access_token') => _present,
    _ => _malformed,
  };
}

const _challengeColumns = <String, (String, bool, int, String?)>{
  'scope': ('TEXT', true, 1, null),
  'challenge_id': ('TEXT', true, 2, null),
  'upload_request_id': ('TEXT', true, 0, null),
  'challenge': ('TEXT', true, 0, null),
  'ack': ('TEXT', true, 0, null),
  'state': ('TEXT', true, 0, null),
  'received_request_id': ('TEXT', false, 0, null),
  'attempt': ('INTEGER', true, 0, '0'),
  'next_due_ms': ('INTEGER', true, 0, null),
  'expires_ms': ('INTEGER', true, 0, null),
  'owner': ('TEXT', false, 0, null),
  'epoch': ('INTEGER', true, 0, '0'),
  'lease_until_ms': ('INTEGER', true, 0, '0'),
  'outcome': ('TEXT', false, 0, null),
  'finalized': ('INTEGER', true, 0, '0'),
  'last_error': ('TEXT', false, 0, null),
  'received_failures': ('INTEGER', true, 0, '0'),
  'request_resets': ('INTEGER', true, 0, '0'),
  'created_ms': ('INTEGER', true, 0, null),
  'updated_ms': ('INTEGER', true, 0, null),
};

bool _validChallenge(Map challenge) {
  if (!_keys(challenge, {
        'id',
        'account_id',
        'dataset_key',
        'connection_id',
        'key_id',
        'targets',
        'comparator_version',
        'issued_at',
        'expires_at',
        'nonce',
        'policy_epoch',
        'mode',
        'score_generation',
      }) ||
      !const [
        'id',
        'account_id',
        'connection_id',
        'key_id',
      ].every((key) => _matches(_accountUuid, challenge[key])) ||
      !_matches(_sha, challenge['dataset_key']) ||
      !_text(challenge['comparator_version']) ||
      (challenge['comparator_version'] as String).length > 80 ||
      !_text(challenge['nonce']) ||
      (challenge['nonce'] as String).length > 128 ||
      !_positive(challenge['policy_epoch']) ||
      !_positive(challenge['score_generation']) ||
      !const {'observe', 'enforce'}.contains(challenge['mode']) ||
      !validCaptureOriginUtc(challenge['issued_at']) ||
      !validCaptureOriginUtc(challenge['expires_at'])) {
    return false;
  }
  final issued = DateTime.parse(challenge['issued_at'] as String);
  final expires = DateTime.parse(challenge['expires_at'] as String);
  final targets = challenge['targets'];
  final seen = <Object?>{};
  return expires.isAfter(issued) &&
      targets is List &&
      targets.isNotEmpty &&
      targets.length <= 3 &&
      targets.every(
        (target) =>
            target is Map &&
            _keys(target, {'source_report_key', 'baseline_revision'}) &&
            _matches(_sha, target['source_report_key']) &&
            seen.add(target['source_report_key']) &&
            _positive(target['baseline_revision']),
      );
}

bool _challengeMatchesAck(Map challenge, Object? value) {
  if (value is! Map) return false;
  // enqueueFromAck serializes the parsed timestamps and the supplied targets.
  // The original ACK can have a different fractional-second representation.
  final normalized = <Object?, Object?>{...value};
  for (final key in ['issued_at', 'expires_at']) {
    final time = value[key];
    if (time is! String || !time.endsWith('Z')) return false;
    final parsed = DateTime.tryParse(time);
    if (parsed == null) return false;
    normalized[key] = parsed.toIso8601String();
  }
  final targets = value['targets'];
  if (targets is! List) return false;
  normalized['targets'] = [
    for (final target in targets)
      if (target is Map)
        {
          'source_report_key': target['source_report_key'],
          'baseline_revision': target['baseline_revision'],
        }
      else
        target,
  ];
  return _validChallenge(normalized) && v3Hash(normalized) == v3Hash(challenge);
}

const _openChallengeStates = {'receivedPending', 'responsePending'};
const _terminalChallengeStates = {'finalized', 'expired', 'abandoned'};

bool _validChallengeRow(Map<String, Object?> row) {
  final challenge = _decode(row['challenge']);
  final ack = _decode(row['ack']);
  return _matches(_sha, row['scope']) &&
      _matches(_uuid, row['upload_request_id']) &&
      (row['received_request_id'] == null ||
          _matches(_uuid, row['received_request_id'])) &&
      (row['owner'] == null || _text(row['owner'])) &&
      (row['last_error'] == null || _text(row['last_error'])) &&
      const {
        null,
        'passed',
        'pending_retry',
        'timeout',
        'identity_mismatch',
        'source_unavailable',
        'inconclusive',
        'infra_exempt',
        'undelivered',
        'login_unavailable',
        'cancelled',
      }.contains(row['outcome']) &&
      (_openChallengeStates.contains(row['state']) ||
          _terminalChallengeStates.contains(row['state'])) &&
      row['finalized'] is int &&
      const {0, 1}.contains(row['finalized']) &&
      (row['finalized'] == 0 || row['state'] == 'finalized') &&
      (row['owner'] != null || row['lease_until_ms'] == 0) &&
      const {
        'attempt',
        'next_due_ms',
        'expires_ms',
        'epoch',
        'lease_until_ms',
        'received_failures',
        'request_resets',
        'created_ms',
        'updated_ms',
      }.every((column) => _unsigned(row[column])) &&
      (row['attempt'] as int) <= 3 &&
      (row['request_resets'] as int) <= 3 &&
      challenge is Map &&
      _validChallenge(challenge) &&
      challenge['id'] == row['challenge_id'] &&
      DateTime.parse(
            challenge['expires_at'] as String,
          ).millisecondsSinceEpoch ==
          row['expires_ms'] &&
      ack is Map &&
      ack['request_id'] == row['upload_request_id'] &&
      _challengeMatchesAck(challenge, ack['challenge']);
}

Future<({RecoveryIntakeReadStatus recovery, RecoveryIntakeReadStatus pending})>
_readLegacyChallenges(DatabaseExecutor db, List<String> tables) async {
  if (!tables.contains(legacyChallengeTable)) {
    return (recovery: _absent, pending: _absent);
  }
  try {
    final columns = await db.rawQuery(
      'PRAGMA table_xinfo($legacyChallengeTable)',
    );
    if (columns.length != _challengeColumns.length ||
        columns.any(
          (c) =>
              _challengeColumns[c['name']] !=
              (c['type'], c['notnull'] == 1, c['pk'], c['dflt_value']),
        )) {
      return (recovery: _malformed, pending: _absent);
    }
    final rows = await db.query(legacyChallengeTable);
    var pending = _absent;
    for (final row in rows) {
      if (!_validChallengeRow(row) || !tables.contains('v3_client_state')) {
        return (recovery: _malformed, pending: pending);
      }
      final upload = row['upload_request_id'];
      final ack = row['ack'] as String;
      final refs = await db.query(
        'v3_client_state',
        columns: ['value'],
        where: 'scope=? AND key IN (?,?)',
        whereArgs: [
          row['scope'],
          'ack:$upload',
          'late_ack:$upload:${v3Hash(_decode(ack))}',
        ],
      );
      if (!refs.any((r) => r['value'] == ack)) {
        return (recovery: _malformed, pending: pending);
      }
      if (_openChallengeStates.contains(row['state'])) pending = _present;
    }
    return (recovery: rows.isEmpty ? _absent : _present, pending: pending);
  } on FormatException {
    return (recovery: _malformed, pending: _absent);
  } on DatabaseException catch (error) {
    if (error.isNoSuchTableError() ||
        error.toString().contains('no such column')) {
      return (recovery: _malformed, pending: _absent);
    }
    return (recovery: _unreadable, pending: _unreadable);
  }
}
