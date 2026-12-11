import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../../../services/community_auth_config.dart';
import '../../community_store.dart' show projectNamespace;
import '../../auth/same_account_resolution.dart';
import '../../auth/official_account_change_completion.dart';
import '../../v3/normal_observation.dart' show normalContributor;
import 'control_v2_codec.dart';
import 'creation_activation.dart';
import '../../reconfirmation/reconfirmation_record.dart';

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);
final _member = RegExp(r'^[1-9][0-9]{0,19}$');
final _fingerprint = RegExp(r'^[0-9a-f]{32}$');
final _dataset = RegExp(r'^[0-9a-f]{64}$');

bool isLegacyKakaoMember(Object? value) =>
    value is String && _member.hasMatch(value);

/// Local provenance of the saved login. Remote authorization still goes
/// through the existing session and access checks.
final class LegacyOwnerLogin {
  LegacyOwnerLogin._(
    this.owner,
    this.member,
    this.connectedAt,
    this.tag,
    this.project,
    this.sessionId,
  );

  final String owner;
  final String member;
  final String connectedAt;
  final String? tag;
  final String project;
  final String? sessionId;

  List<Object?> get identity => [owner, member, connectedAt, tag, project];

  static LegacyOwnerLogin? read(String? raw, CommunityAuthConfig config) {
    if (raw == null || !config.isConfigured) return null;
    try {
      final data = jsonDecode(raw);
      if (data
          case {
            'v': final int version,
            'state': 'active',
            'user_id': final String owner,
            'kakao_id': final String member,
            'connected_at': final String connected,
            'access_token': final String access,
            'refresh_token': final String refresh,
            'expires_at': final int expires,
          }
          when version == 1 &&
              _uuid.hasMatch(owner) &&
              isLegacyKakaoMember(member) &&
              refresh.trim().isNotEmpty &&
              expires > 0 &&
              expires <= 8640000000000) {
        final connectedAt = DateTime.tryParse(connected)?.toUtc();
        if (connectedAt == null) return null;
        final tag = data['login_instance'];
        if (tag != null && (tag is! String || !_uuid.hasMatch(tag))) {
          return null;
        }
        final parts = access.split('.');
        if (parts.length != 3 || parts.any((part) => part.isEmpty)) return null;
        final claims = jsonDecode(
          utf8.decode(base64Url.decode(base64Url.normalize(parts[1]))),
        );
        if (claims is! Map ||
            claims['iss'] != '${config.supabaseUrl}/auth/v1' ||
            claims['sub'] != owner) {
          return null;
        }
        return LegacyOwnerLogin._(
          owner,
          member,
          connectedAt.toIso8601String(),
          tag as String?,
          projectNamespace(config.supabaseUrl),
          claims['session_id'] is String ? claims['session_id'] as String : null,
        );
      }
    } on FormatException {
      return null;
    }
    return null;
  }
}

typedef LegacyOwnerScope = ({
  String? local,
  bool positive,
  String? fingerprint,
  String? dataset,
  String? project,
  String? workGeneration,
  String? sourceGeneration,
  List<Object?> authority,
});

Future<String?> _meta(DatabaseExecutor db, String key) async {
  final rows = await db.query(
    'meta',
    columns: ['value'],
    where: 'key=?',
    whereArgs: [key],
  );
  if (rows.isEmpty) return null;
  final value = rows.single['value'];
  if (value is! String || value.isEmpty) {
    throw const FormatException('legacy_scope_meta');
  }
  return value;
}

/// Only current context and journal rows can supply the matching pair.
/// Historical local dataset IDs never participate in the current comparison.
Future<LegacyOwnerScope> readLegacyOwnerScope(
  DatabaseExecutor db, {
  required LegacyOwnerLogin? login,
  required String? dataset,
  required bool requirePositive,
  required bool bindLegacyLogin,
  ReconfirmationRecord? checkedReconfirmation,
  SameAccountOwnerProof? checkedSameAccountResolution,
  CompletedOfficialChangeOwnerProof? checkedOfficialChange,
}) async {
  final local = await _meta(db, 'local_dataset_id');
  if (local != null && !_uuid.hasMatch(local)) {
    throw const FormatException('legacy_scope_local');
  }
  final history = jsonDecode(await _meta(db, 'dataset_history') ?? '[]');
  if (history is! List) throw const FormatException('legacy_scope_history');
  final rotated = <String>{};
  for (final entry in history) {
    if (entry case {
      'dataset_id': final String? old,
      'reason': final String reason,
      'rotated_at': final String at,
    } when reason.isNotEmpty && DateTime.tryParse(at) != null) {
      if (old == null) continue;
      if (old != local && _uuid.hasMatch(old) && rotated.add(old)) continue;
    }
    throw const FormatException('legacy_scope_history');
  }

  if (await _meta(db, 'revoke_pending') != null) {
    throw const FormatException('legacy_scope_pending');
  }
  var completedChange = false;
  if (await _meta(db, reconfirmationFenceKey) != null) {
    final reconfirmed = checkedReconfirmation != null &&
        await _meta(db, reconfirmationKey) == checkedReconfirmation.encoded;
    final sameAccount = checkedSameAccountResolution != null &&
        await checkedSameAccountResolution.matchesIn(db);
    completedChange = checkedOfficialChange != null &&
        await checkedOfficialChange.matchesIn(db);
    if (!reconfirmed && !sameAccount && !completedChange) {
      throw const FormatException('legacy_scope_pending');
    }
  }
  if ((await db.rawQuery(
    "SELECT 1 FROM meta WHERE substr(key,1,17)='deletion_pending:' LIMIT 1",
  )).isNotEmpty) {
    throw const FormatException('legacy_scope_pending');
  }

  final authTable = (await db.rawQuery(
    "SELECT 1 FROM sqlite_master WHERE type='table' AND name='auth_authority'",
  )).isNotEmpty;
  final auth = authTable
      ? await db.query('auth_authority')
      : const <Map<String, Object?>>[];
  final row = auth.isEmpty ? null : auth.single;
  if ((bindLegacyLogin && row != null) ||
      (row != null &&
          (row['id'] != 1 ||
              row['format_version'] != 1 ||
              row['auth_generation'] is! int ||
              (row['auth_generation'] as int) < 1 ||
              row['phase'] != 'stable' ||
              row['pending_op_id'] != null ||
              row['owner_id'] != login?.owner ||
              row['login_instance'] != login?.tag ||
              login?.tag == null ||
              row['db_incarnation'] != await _meta(db, 'db_incarnation'))) ||
      (row == null && requirePositive && login?.tag != null)) {
    throw const FormatException('legacy_scope_authority');
  }

  final fp = login == null ? null : normalContributor(login.owner);
  String? observedFp;
  String? observedDs;
  String? observedProject;
  var positive = completedChange;
  void check(
    Map<String, Object?> row, {
    required bool current,
    required bool canProve,
  }) {
    final owner = row['contributor_fingerprint'];
    final ds = row['dataset_key'];
    final project = row['project_namespace'];
    // 형식 이상(손상/비정상 값)과 실제 값 충돌(정상 값끼리 어긋남)을 구분한다.
    // 채택 경로(legacy_adoption_intake.dart:306,415)는 on FormatException으로
    // 받으므로 두 경우 모두 채택 거절 동작은 같다. 판정(V4) 경로만 다르게
    // 쓴다: 형식 이상은 손상 DB fail-closed(Unknown), 실제 충돌만 영구 거절.
    if ((owner != null &&
            (owner is! String || !_fingerprint.hasMatch(owner))) ||
        (ds != null && (ds is! String || !_dataset.hasMatch(ds))) ||
        (project != null && (project is! String || project.isEmpty))) {
      throw const FormatException('legacy_scope_malformed');
    }
    if ((owner != null &&
            ((fp != null && owner != fp) ||
                (observedFp != null && owner != observedFp))) ||
        (ds != null &&
            ((dataset != null && ds != dataset) ||
                (observedDs != null && ds != observedDs))) ||
        (project != null &&
            ((login != null && project != login.project) ||
                (observedProject != null && project != observedProject)))) {
      throw const FormatException('legacy_scope_conflict');
    }
    if (!current) return;
    observedFp ??= owner as String?;
    observedDs ??= ds as String?;
    observedProject ??= project as String?;
    positive |=
        canProve &&
        fp != null &&
        dataset != null &&
        owner == fp &&
        ds == dataset;
  }

  for (final context in await db.query('context')) {
    final state = context['state'];
    if (context['id'] != 1 || (state != 'active' && state != 'inactive')) {
      throw const FormatException('legacy_scope_context');
    }
    // Inactive bindings can contradict a scope but do not prove its owner.
    final connection = context['connection_id'];
    final epoch = context['writer_epoch'];
    final grant = context['consent_grant_id'];
    check(
      context,
      current: true,
      canProve:
          state == 'active' &&
          local != null &&
          connection is String &&
          connection.isNotEmpty &&
          epoch is int &&
          epoch > 0 &&
          grant is String &&
          grant.isNotEmpty,
    );
  }
  // DISTINCT keeps an ordinary bulk capture from materializing one Dart map per event.
  final scopes = await db.query(
    'source_journal',
    distinct: true,
    columns: [
      'local_dataset_id',
      'project_namespace',
      'dataset_key',
      'contributor_fingerprint',
      'connection_id IS NOT NULL AS has_connection',
      'consent_grant_id IS NOT NULL AS has_grant',
    ],
  );
  final unclassified = <Map<String, Object?>>[];
  for (final scope in scopes) {
    final id = scope['local_dataset_id'];
    if (id is String && rotated.contains(id)) continue;
    final current = local != null && id == local;
    final attributed = scope['contributor_fingerprint'] != null;
    // A local capture made without an active context can still constrain the
    // current dataset and project. It carries no positive owner evidence.
    if (requirePositive &&
        (!current ||
            scope['project_namespace'] == null ||
            (attributed
                ? scope['dataset_key'] == null
                : scope['has_connection'] != 0 || scope['has_grant'] != 0))) {
      throw const FormatException('legacy_scope_unclassified');
    }
    if (current) {
      check(scope, current: true, canProve: attributed);
    } else {
      unclassified.add(scope);
    }
  }
  for (final scope in unclassified) {
    check(scope, current: false, canProve: false);
  }
  if (requirePositive && !positive) {
    throw const FormatException('legacy_scope_no_current_match');
  }
  return (
    local: local,
    positive: positive,
    fingerprint: observedFp,
    dataset: observedDs,
    project: observedProject,
    workGeneration: await _meta(db, 'work_generation'),
    sourceGeneration: await _meta(db, 'source_generation'),
    authority: row == null
        ? const []
        : [row['auth_generation'], row['owner_id'], row['login_instance']],
  );
}

final class LegacyOwnerEvidence {
  const LegacyOwnerEvidence({
    required this.digest,
    required this.usesSession,
    required this.protect,
    required this.reread,
    required this.checkSql,
    this.version = 2,
    this.oldPathDigests = const [],
    this.personalRole,
  });

  final String digest;
  final int version;
  final List<String> oldPathDigests;
  final String? personalRole;

  bool matchesStored(int? storedVersion, String? storedDigest, String phase) {
    if (storedVersion == version && storedDigest == digest) return true;
    return storedVersion == 1 &&
        const {'PREPARED', 'SQL_PREPARED'}.contains(phase) &&
        oldPathDigests.where((candidate) => candidate == storedDigest).length ==
            1;
  }

  final bool usesSession;
  final Future<T> Function<T>(Future<T> Function()) protect;
  final Future<LegacyOwnerEvidence?> Function() reread;
  final Future<void> Function(DatabaseExecutor) checkSql;

  Future<void> verify() async {
    final current = await reread();
    if (current == null ||
        current.version != version ||
        current.digest != digest ||
        current.oldPathDigests.length != oldPathDigests.length ||
        !current.oldPathDigests.toSet().containsAll(oldPathDigests)) {
      throw const CreationActivationRefused('creation_binding_mismatch');
    }
  }
}

String legacyOwnerScopeDigest(Object? evidence) =>
    sha256.convert(utf8.encode(controlV2Canonical(evidence))).toString();
