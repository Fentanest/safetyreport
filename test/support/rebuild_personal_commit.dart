import 'dart:convert';
import 'package:flutter_test/flutter_test.dart' show expect, hasLength;
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/rebuild/community_rebuild.dart' show communityRebuildRequiredVersion;
import 'package:safetyreport/community/capture/rebuild_helpers.dart';
import 'package:safetyreport/community/rebuild/personal_rebuild_state.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/raw_detail.dart';

/// A real private commit for state-machine fixtures. Never forges a fetched
/// checkpoint from a shared staging row or a fake detail_status row.
/// The fetched item and its proof are written to the personal DB in one tx,
/// exactly like `SyncEngine._markRebuildItem`.
Future<void> saveSyntheticRebuildCommit(
  CommunityStore? store,
  String run,
  String id,
) async {
  final raw = prepareRawDetail({
    'result': {'C_NO': id, 'C_NOW': 10, 'C_A_CONTENTS': 'synthetic fixture'},
  });
  await LocalDbService.upsertReport(
    Report.fromJson({'ID': id, '신고명': 'synthetic fixture', '상태': '처리완료'}),
    'other',
    '',
    rawDetail: RawDetailUpsert(
      zlib: compressRawDetail(raw.canonical),
      sha256: raw.sha256,
      size: raw.canonical.length,
      fetchedAt: '2026-11-14T00:00:00Z',
      source: 'rebuild',
    ),
  );
  final personal = await LocalDbService.db;
  await personal.transaction((tx) async {
    final generation = await PersonalRebuildState.ensureGeneration(tx);
    await PersonalRebuildState.registerItems(tx, run, [id]);
    final proof = await readRebuildPersonalCommit(tx, id);
    await PersonalRebuildState.updateItem(tx, run, id, (item) => {
      ...item,
      'state': 'fetched',
      'attempts': (item['attempts'] as num).toInt() + 1,
      'proof': {'run_id': run, 'generation': generation, ...proof},
    });
  });
}

/// An item in any state without a private commit (pending, failed_*).
Future<void> seedPersonalRebuildItem(
  String run,
  String id,
  String state, {
  int attempts = 0,
  String? lastError,
  String? lastListLabel,
}) async {
  final personal = await LocalDbService.db;
  await personal.transaction((tx) async {
    await PersonalRebuildState.registerItems(tx, run, [id]);
    await PersonalRebuildState.updateItem(tx, run, id, (item) => {
      ...item,
      'state': state,
      'attempts': attempts,
      'last_error': lastError,
      'last_list_label': lastListLabel,
    });
  });
}

/// Seeds one run header in the personal DB (the old shared `rebuild_jobs` insert).
/// Returns the personal generation the run was written under.
Future<String> seedPersonalRebuildJob({
  String runId = 'old-run',
  String namespace = 'ns-1',
  String state = 'running',
  String phase = 'collect',
  String updatedAt = '2026-01-01T00:00:00Z',
  Map<String, Object?> extra = const {},
  String requiredVersion = communityRebuildRequiredVersion,
}) async {
  final personal = await LocalDbService.db;
  return personal.transaction((tx) async {
    final generation = await PersonalRebuildState.ensureGeneration(tx);
    await PersonalRebuildState.insertJob(
      tx,
      PersonalRebuildState.scopeKey(requiredVersion, generation, namespace),
      {
        'run_id': runId,
        'required_version': requiredVersion,
        'generation': generation,
        'source_account_namespace': namespace,
        'state': state,
        'phase': phase,
        'updated_at': updatedAt,
        'list_complete': 0,
        'counts_json': '{}',
        ...extra,
      },
    );
    return generation;
  });
}

/// Every run header in the personal DB (test-only scan of the `rebuild_v2:job:` rows).
Future<List<Map<String, Object?>>> personalRebuildJobRows() async {
  final personal = await LocalDbService.db;
  final rows = await personal.query(
    'sync_meta',
    where: 'key>=? AND key<?',
    whereArgs: [PersonalRebuildState.jobPrefix, 'rebuild_v2:job;'],
    orderBy: 'key',
  );
  return [
    for (final r in rows)
      Map<String, Object?>.from(jsonDecode(r['value']! as String) as Map),
  ];
}

/// Removes every run header and scope pointer (a device that never recorded a rebuild).
Future<void> deletePersonalRebuildJobs() async {
  final personal = await LocalDbService.db;
  await personal.delete(
    'sync_meta',
    where: '(key>=? AND key<?) OR (key>=? AND key<?)',
    whereArgs: [
      PersonalRebuildState.jobPrefix,
      'rebuild_v2:job;',
      PersonalRebuildState.activePrefix,
      'rebuild_v2:active;',
    ],
  );
}

/// Sets fields on the only run header (the old `UPDATE rebuild_jobs SET ...`).
Future<void> updateOnlyPersonalRebuildJob(Map<String, Object?> fields) async {
  final jobs = await personalRebuildJobRows();
  expect(jobs, hasLength(1));
  final personal = await LocalDbService.db;
  await personal.transaction(
    (tx) => PersonalRebuildState.updateJob(
      tx,
      jobs.single['run_id']! as String,
      fields,
    ),
  );
}
