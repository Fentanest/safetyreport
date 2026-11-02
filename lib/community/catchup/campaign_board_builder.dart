// M2 CampaignBoardBuilder (D53 Q1): campaign board(`CampaignItem` 목록) 산출.
//
// 읽기 전용이다. revision을 만들지 않고 journal·raw를 바꾸지 않는다.
// 미동결 attempt는 저장 상태에서 live 산출하고, 동결된 attempt는
// `campaign_attempt_items`의 동결 판을 그대로 돌려준다(K14: 이후 raw 준비·삭제가
// `board_changed`를 만들지 않는다).
library;

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../campaign/campaign_store.dart';
import '../campaign/manifest.dart';
import '../campaign/run_key.dart';
import '../capture/raw_capture_source.dart'
    show RawSnapshotLoad, RawSnapshotState, loadStoredRawSnapshot;
import '../v3/wire.dart' show v3SourceKey;
import 'catchup_model.dart';

final _hex64 = RegExp(r'^[0-9a-f]{64}$');

class CampaignBoardBuilder {
  CampaignBoardBuilder({
    required this.db,
    required this.campaign,
    Future<RawSnapshotLoad> Function(String)? loadRaw,
  }) : loadRaw = loadRaw ?? loadStoredRawSnapshot;

  final DatabaseExecutor db;
  final CampaignStore campaign;
  final Future<RawSnapshotLoad> Function(String) loadRaw;

  /// lane 호출 직전의 board. 현재 open attempt가 동결됐으면 동결 판, 아니면 live.
  Future<List<CampaignItem>> items(
    CampaignRunKey key,
    CatchupBinding binding,
  ) async {
    final run = await campaign.loadRun(key);
    if (run != null && run.checkpoint['manifest_sha256'] is String) {
      final pages = await campaign.loadFrozenPages(key, run.attemptSeq);
      if (pages.isNotEmpty) {
        return sortCampaignItemsAscii([
          for (final page in pages)
            for (final item in page) CampaignItem.fromJson(item),
        ]);
      }
    }
    return live(binding);
  }

  /// 저장 상태에서 board를 산출한다. 조용히 빼는 항목은 없다(K6).
  Future<List<CampaignItem>> live(CatchupBinding b) async {
    final rows = await db.rawQuery(
      '''
SELECT j.source_report_id, j.source_revision, j.blocked_reason, j.eligible,
 j.personal_save_state, j.connection_id, j.writer_epoch, j.consent_grant_id
FROM source_journal j JOIN (
 SELECT source_report_id, MAX(source_revision) AS rev FROM source_journal
 WHERE local_dataset_id=? AND dataset_key=? AND contributor_fingerprint=?
 GROUP BY source_report_id
) r ON j.source_report_id=r.source_report_id AND j.source_revision=r.rev
WHERE j.local_dataset_id=? ORDER BY j.source_report_id
''',
      [b.local, b.dataset, b.fingerprint, b.local],
    );
    final out = <CampaignItem>[];
    for (final row in rows) {
      final id = row['source_report_id'] as String;
      final key = v3SourceKey(id);
      final latestRev = (row['source_revision'] as num).toInt();
      if (row['blocked_reason'] == 'deleted_by_user') {
        out.add(_item(key, latestRev, null, null, 'exclusion_requested',
            'user_deleted'));
        continue;
      }
      if (row['eligible'] != 1) {
        out.add(_item(key, latestRev, null, null, 'exclusion_requested',
            'policy_ineligible'));
        continue;
      }
      final mine = row['connection_id'] == b.connection &&
          row['writer_epoch'] == b.epoch &&
          row['consent_grant_id'] == b.grant;
      if (!mine || row['personal_save_state'] != 'saved') {
        // binding 일치 journal 근거가 아직 없다(rebind 전): 다른 binding 행으로
        // 대체하지 않고 상태를 붙여 남긴다.
        out.add(_item(key, latestRev, null, null, 'unresolved', null));
        continue;
      }
      RawSnapshotLoad loaded;
      try {
        loaded = await loadRaw(id);
      } catch (_) {
        out.add(_item(key, latestRev, null, null, 'raw_missing', null));
        continue;
      }
      switch (loaded.state) {
        case RawSnapshotState.ready:
          final snap = loaded.snapshot;
          final raw = snap == null ? null : snap['raw'];
          final rawSha = raw is Map ? raw['sha256'] : null;
          final supp = snap == null ? null : snap['supplement_sha256'];
          if (rawSha is String &&
              _hex64.hasMatch(rawSha) &&
              (supp == null || (supp is String && _hex64.hasMatch(supp)))) {
            out.add(_item(key, latestRev, rawSha, supp as String?, 'candidate',
                null));
          } else {
            out.add(_item(key, latestRev, null, null, 'raw_corrupt', null));
          }
        case RawSnapshotState.corrupt:
        case RawSnapshotState.unsupported:
          out.add(_item(key, latestRev, null, null, 'raw_corrupt', null));
        case RawSnapshotState.missing:
        case RawSnapshotState.unavailable:
          out.add(_item(key, latestRev, null, null, 'raw_missing', null));
      }
    }
    return sortCampaignItemsAscii(out);
  }

  CampaignItem _item(String key, int rev, String? raw, String? supp,
          String state, String? reason) =>
      CampaignItem(
        sourceReportKey: key,
        rawSha256: raw,
        supplementSha256: supp,
        contentRevision: rev,
        state: state,
        exclusionReason: reason,
      );
}
