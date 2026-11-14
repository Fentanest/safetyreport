import 'dart:convert';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/capture/rebuild_helpers.dart';
import 'package:safetyreport/models/report.dart';
import 'package:safetyreport/services/local_db_service.dart';
import 'package:safetyreport/services/raw_detail.dart';

/// A real private commit for state-machine fixtures. Never forges a fetched
/// checkpoint from a shared staging row or a fake detail_status row.
Future<void> saveSyntheticRebuildCommit(
  CommunityStore store,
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
  final proof = await readRebuildPersonalCommit(await LocalDbService.db, id);
  await store.setMeta(
    rebuildPersonalCommitKey(run, id),
    jsonEncode({
      'run_id': run,
      'local_dataset_id': await store.localDatasetId(),
      ...proof,
    }),
  );
}
