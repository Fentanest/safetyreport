/// ACK `challenge` block (contracts `challenge.schema.json`) as stored locally.
library;

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _hex64 = RegExp(r'^[0-9a-f]{64}$');
final _utc = RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$');

class ChallengeTarget {
  const ChallengeTarget(this.sourceReportKey, this.baselineRevision);
  final String sourceReportKey;
  final int baselineRevision;
  Map<String, Object?> toJson() => {
    'source_report_key': sourceReportKey,
    'baseline_revision': baselineRevision,
  };
}

class IssuedChallenge {
  const IssuedChallenge({
    required this.id,
    required this.accountId,
    required this.datasetKey,
    required this.connectionId,
    required this.keyId,
    required this.targets,
    required this.comparatorVersion,
    required this.issuedAt,
    required this.expiresAt,
    required this.nonce,
    required this.policyEpoch,
    required this.mode,
    required this.scoreGeneration,
  });

  final String id, accountId, datasetKey, connectionId, keyId;
  final List<ChallengeTarget> targets;
  final String comparatorVersion, nonce, mode;
  final DateTime issuedAt, expiresAt;
  final int policyEpoch, scoreGeneration;

  Map<String, Object?> toJson() => {
    'id': id,
    'account_id': accountId,
    'dataset_key': datasetKey,
    'connection_id': connectionId,
    'key_id': keyId,
    'targets': [for (final t in targets) t.toJson()],
    'comparator_version': comparatorVersion,
    'issued_at': issuedAt.toUtc().toIso8601String(),
    'expires_at': expiresAt.toUtc().toIso8601String(),
    'nonce': nonce,
    'policy_epoch': policyEpoch,
    'mode': mode,
    'score_generation': scoreGeneration,
  };
}

sealed class ChallengeAckParse {
  const ChallengeAckParse();
}

/// ACK carried `challenge: null` (no challenge for this upload).
class ChallengeAckNone extends ChallengeAckParse {
  const ChallengeAckNone();
}

class ChallengeAckIssued extends ChallengeAckParse {
  const ChallengeAckIssued(this.challenge);
  final IssuedChallenge challenge;
}

/// Present but not usable. Never turned into a score-relevant outcome.
class ChallengeAckMalformed extends ChallengeAckParse {
  const ChallengeAckMalformed(this.reason);
  final String reason;
}

/// Parse `ack['challenge']`. A key that is absent is malformed (the upload ACK
/// validator already requires the key), `null` means no challenge.
ChallengeAckParse parseAckChallenge(Map<String, Object?> ack) {
  if (!ack.containsKey('challenge')) {
    return const ChallengeAckMalformed('challenge_key_missing');
  }
  final raw = ack['challenge'];
  if (raw == null) return const ChallengeAckNone();
  if (raw is! Map) return const ChallengeAckMalformed('challenge_not_object');
  String? uuid(String k) {
    final v = raw[k];
    return v is String && _uuid.hasMatch(v) ? v : null;
  }

  int? posInt(String k) {
    final v = raw[k];
    return v is int && v >= 1 && v <= 9007199254740991 ? v : null;
  }

  DateTime? time(String k) {
    final v = raw[k];
    return v is String && _utc.hasMatch(v) ? DateTime.tryParse(v) : null;
  }

  final id = uuid('id'), account = uuid('account_id');
  final connection = uuid('connection_id'), key = uuid('key_id');
  final dataset = raw['dataset_key'];
  final version = raw['comparator_version'], nonce = raw['nonce'];
  final policy = posInt('policy_epoch'),
      generation = posInt('score_generation');
  final issued = time('issued_at'), expires = time('expires_at');
  final mode = raw['mode'];
  final rawTargets = raw['targets'];
  if (id == null ||
      account == null ||
      connection == null ||
      key == null ||
      dataset is! String ||
      !_hex64.hasMatch(dataset) ||
      version is! String ||
      version.isEmpty ||
      version.length > 80 ||
      nonce is! String ||
      nonce.isEmpty ||
      nonce.length > 128 ||
      policy == null ||
      generation == null ||
      issued == null ||
      expires == null ||
      (mode != 'observe' && mode != 'enforce') ||
      rawTargets is! List ||
      rawTargets.isEmpty ||
      rawTargets.length > 3) {
    return const ChallengeAckMalformed('challenge_shape_invalid');
  }
  final targets = <ChallengeTarget>[];
  final seen = <String>{};
  for (final t in rawTargets) {
    final k = t is Map ? t['source_report_key'] : null;
    final r = t is Map ? t['baseline_revision'] : null;
    if (k is! String ||
        !_hex64.hasMatch(k) ||
        !seen.add(k) ||
        r is! int ||
        r < 1 ||
        r > 9007199254740991) {
      return const ChallengeAckMalformed('challenge_target_invalid');
    }
    targets.add(ChallengeTarget(k, r));
  }
  if (!expires.isAfter(issued)) {
    return const ChallengeAckMalformed('challenge_time_invalid');
  }
  return ChallengeAckIssued(
    IssuedChallenge(
      id: id,
      accountId: account,
      datasetKey: dataset,
      connectionId: connection,
      keyId: key,
      targets: targets,
      comparatorVersion: version,
      issuedAt: issued.toUtc(),
      expiresAt: expires.toUtc(),
      nonce: nonce,
      policyEpoch: policy,
      mode: mode as String,
      scoreGeneration: generation,
    ),
  );
}
