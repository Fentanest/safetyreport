import 'dart:convert';

import 'package:safetyreport/community/auth/shared_scope_assessment.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart';

const _date = '2026-01-01T00:00:00.000Z';
const _change = '11111111-1111-4111-8111-111111111111';

Future<void> seedUnsharedStartup(CommunityStore store) async {
  await store.deactivateContext('gate:kakao_required');
  await store.db.insert('rebuild_jobs', {
    'run_id': 'baseline-test',
    'required_version': communityRebuildRequiredVersion,
    'local_dataset_id': await store.localDatasetId(),
    'source_account_namespace': 'fixture-local-account',
    'state': RebuildStates.completed,
    'phase': 'done',
    'confirmed_at': communityRebuildFreshInstallBaseline,
    'started_at': _date,
    'updated_at': _date,
    'completed_at': _date,
    'list_complete': 1,
    'counts_json': '{"baseline":"fresh_install"}',
  });
}

/// The S20 export's 2.7.6 row shape and key set. Identifiers, hashes, times and
/// values omitted from the export are synthetic. The storage test also runs
/// the real official login preparation writer.
Future<String> seedLegacyUnsharedOwnerChange(
  CommunityStore store, {
  String? targetDigest,
}) async {
  await seedUnsharedStartup(store);
  final raw = jsonEncode({
    'v': 1,
    'change_id': _change,
    'target_digest': targetDigest ?? 'a' * 64,
    'remote_disposition': 'pending',
    'remote_scopes': [
      {
        'owner': null,
        'namespace': null,
        'context': (await store.db.query('context')).single,
        'history': <Object?>[],
      },
    ],
    'external_stamp': 'b' * 64,
    'fenced_sql_stamp': 'c' * 64,
  });
  for (final entry in {
    'access_denial_revision_v1': '1',
    'access_explicit_denial_v1': 'kakao_required',
    'dataset_history': '[]',
    'db_incarnation': '22222222-2222-4222-8222-222222222222',
    'official_account_change_receipt:$_change': '{"v":1,"effects":[]}',
    sharedScopeChangeRecordKey: raw,
  }.entries) {
    await store.setMeta(entry.key, entry.value);
  }
  return raw;
}
