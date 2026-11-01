// Campaign ingest envelope 입력 (V3 lane raw event 모양).
//
// manifest target을 실제 저장 source에 연결한다: board 항목의
// (sourceReportKey, rawSha256, supplementSha256, contentRevision)을
// journal 행 + 저장 raw snapshot과 대조해 원래 ID·raw bytes·supplement·
// binding/revision을 읽어 기존 정상 v3 input 형태로 만든다.
// raw 부재·불일치 항목은 제외하고 unresolved로 돌려준다 (manifest에는
// 그대로 남아 reconcile이 판정한다). metadata JSON을 원문 대용으로 쓰지 않는다.
library;

import 'dart:convert';

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../capture/raw_capture_source.dart'
    show RawSnapshotLoad, RawSnapshotState;
import '../v3/persistence.dart' show v3StateScope;
import '../v3/run_identity.dart' show UploadRunSnapshot;
import '../v3/source_queue.dart' show v3ReadyInput;
import '../v3/wire.dart' show v3SourceKey;
import 'manifest.dart';

/// campaign lane head namespace. normal lane은 '' 그대로 쓴다.
/// generation까지 포함해 lane·세대가 다르면 head/event_id를 공유하지
/// 않는다. 같은 report라도 normal head를 campaign이 재사용해 purpose가
/// 섞이는 일이 없고, 기존 signed event를 변조하지도 않는다 (P2-A).
String campaignHeadNamespace(Object? generation) =>
    'campaign:${generation ?? 'x'}:';

/// board 항목과 저장 원문 대조 결과.
class ResolvedCampaignInputs {
  const ResolvedCampaignInputs({
    required this.inputs,
    required this.unresolved,
    required this.revisions,
  });

  /// 전송 가능한 v3 raw event 입력 (결정적·멱등).
  final List<Map<String, Object?>> inputs;

  /// 저장 원문과 이어지지 않은 board 항목 (manifest에는 남는다).
  final List<CampaignItem> unresolved;

  /// source_report_id별 manifest 확정 revision. v3 event에 그대로 싣는다
  /// (head+1이 아님). head가 다른 revision·content를 가리키면 재사용하지
  /// 않고 unresolved로 둔다.
  final Map<String, int> revisions;
}

/// 저장 journal + 저장 raw에서 campaign envelope 입력을 만든다.
///
/// 대조 키: `v3SourceKey(source_report_id) == item.sourceReportKey`인
/// journal 행 중 local/dataset/binding이 snapshot scope와 같은 행의
/// `source_revision == item.contentRevision`인 것을 고르고, 저장 raw의
/// sha256/supplement sha256이 항목과 일치할 때만 input으로 만든다.
/// input 모양은 정상 lane과 같은 `v3ReadyInput`이며 collection_purpose만
/// `campaign`으로 둔다.
Future<ResolvedCampaignInputs> resolveCampaignRawInputs({
  required DatabaseExecutor journalDb,
  required Future<RawSnapshotLoad> Function(String) loadRaw,
  required UploadRunSnapshot snapshot,
  required List<CampaignItem> sorted,
  required DateTime Function() now,
  required String headNamespace,
}) async {
  final byKey = <String, CampaignItem>{
    for (final item in sorted) item.sourceReportKey: item,
  };
  final inputs = <Map<String, Object?>>[];
  final matched = <String>{};
  final revisions = <String, int>{};
  final rows = await journalDb.query(
    'source_journal',
    columns: [
      'source_report_id',
      'source_revision',
      'dataset_key',
      'contributor_fingerprint',
      'connection_id',
      'writer_epoch',
      'consent_grant_id',
    ],
    where: 'local_dataset_id=? AND dataset_key=?',
    whereArgs: [snapshot.localDatasetId, snapshot.datasetKey],
  );
  for (final row in rows) {
    if (row['contributor_fingerprint'] != snapshot.contributorFingerprint ||
        row['connection_id'] != snapshot.connectionId ||
        row['writer_epoch'] != snapshot.writerEpoch ||
        row['consent_grant_id'] != snapshot.consentGrantId) {
      continue;
    }
    final reportId = row['source_report_id'];
    if (reportId is! String) continue;
    final item = byKey[v3SourceKey(reportId)];
    if (item == null || matched.contains(item.sourceReportKey)) continue;
    if (row['source_revision'] != item.contentRevision) continue;
    RawSnapshotLoad loaded;
    try {
      loaded = await loadRaw(reportId);
    } catch (_) {
      continue;
    }
    final rawSnapshot = loaded.snapshot;
    if (loaded.state != RawSnapshotState.ready || rawSnapshot == null) {
      continue;
    }
    final raw = rawSnapshot['raw'];
    if (raw is! Map) continue;
    if (raw['sha256'] != item.rawSha256) continue;
    if (rawSnapshot['supplement_sha256'] != item.supplementSha256) continue;
    // 같은 lane·세대 head가 있으면 revision·content가 같을 때만 재사용한다.
    // 다르면 덮어쓰지 않고 unresolved로 둔다 (재대조 대상).
    // v3_client_state가 아직 없으면 head가 없는 것과 같다.
    Map<String, Object?>? head;
    int sharedMax = 0;
    int normalRev = 0;
    try {
      final scope = v3StateScope(
        owner: snapshot.owner,
        dataset: snapshot.datasetKey,
        local: snapshot.localDatasetId,
      );
      final headRows = await journalDb.query(
        'v3_client_state',
        columns: ['value'],
        where: 'scope=? AND key=?',
        whereArgs: [scope, 'head:$headNamespace$reportId'],
      );
      if (headRows.isNotEmpty) {
        head = (jsonDecode(headRows.single['value'] as String) as Map)
            .cast<String, Object?>();
      }
      // 서버 identity 공간 단조성 floor (P2-A): 다른 lane이 이미 보낸
      // revision보다 낮은 manifest target은 stale이므로 unresolved로 둔다.
      // rev 행(단조 카운터)과 normal head를 함께 본다.
      final revRows = await journalDb.query(
        'v3_client_state',
        columns: ['value'],
        where: 'scope=? AND key=?',
        whereArgs: [scope, 'rev:$reportId'],
      );
      if (revRows.isNotEmpty) {
        final rev = (jsonDecode(revRows.single['value'] as String) as Map)
            .cast<String, Object?>();
        sharedMax = (rev['max'] as int?) ?? 0;
      }
      if (headNamespace.isEmpty) {
        normalRev = (head?['revision'] as int?) ?? 0;
      } else {
        final normalRows = await journalDb.query(
          'v3_client_state',
          columns: ['value'],
          where: 'scope=? AND key=?',
          whereArgs: [scope, 'head:$reportId'],
        );
        if (normalRows.isNotEmpty) {
          final normalHead =
              (jsonDecode(normalRows.single['value'] as String) as Map)
                  .cast<String, Object?>();
          normalRev = (normalHead['revision'] as int?) ?? 0;
        }
      }
    } catch (_) {
      head = null;
    }
    var headMatched = false;
    if (head != null) {
      if (head['revision'] != item.contentRevision) continue;
      final headEvent = head['event'];
      if (headEvent is! Map) continue;
      final headRaw = headEvent['raw'];
      if (headRaw is! Map ||
          headRaw['sha256'] != item.rawSha256 ||
          headEvent['supplement_sha256'] != item.supplementSha256) {
        continue;
      }
      headMatched = true;
    }
    if (!headMatched) {
      // 같은 lane·세대 head 일치가 아니면 서버 공간 단조성을 본다:
      // 다른 lane이 이미 더 높은 revision을 보냈으면 이 target은 stale이다.
      final floor = sharedMax > normalRev ? sharedMax : normalRev;
      if (floor > item.contentRevision) continue;
    }
    matched.add(item.sourceReportKey);
    revisions[reportId] = item.contentRevision;
    final input = v3ReadyInput(reportId, rawSnapshot, now());
    input['metadata'] = {
      ...(input['metadata'] as Map).cast<String, Object?>(),
      'collection_purpose': 'campaign',
    };
    inputs.add(input);
  }
  return ResolvedCampaignInputs(
    inputs: inputs,
    unresolved: [
      for (final item in sorted)
        if (!matched.contains(item.sourceReportKey)) item,
    ],
    revisions: revisions,
  );
}
