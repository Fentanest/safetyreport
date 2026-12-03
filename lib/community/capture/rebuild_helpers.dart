import '../upload/share_upload_service.dart';
import '../v3/normal_observation.dart';
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import '../../services/raw_detail.dart' show decompressAndVerifyRawDetail;
import 'canonical_json.dart';
// rebuild 모드 상세 오류 분류 + staging 병합 (rebuild.md).
//
// - 재시도 가능한 상세 오류는 failed_retryable로 남긴다. 5건 연속 또는
//   한 신고에서 5회 누적되면 사용자가 이어서 진행할 때까지 수집을 멈춘다.
// - 접근 거절·삭제된 원본 → failed_permanent (+ 당시 목록 라벨을 last_list_label 에)
// - 로그인 실패·토큰 만료 → run 전체 paused(auth) — 호출자가 먼저 rethrow 한다.
import 'package:sqflite/sqflite.dart';

import '../community_store.dart';

/// Only a decoded, explicit permanent rejection may discard a work obligation.
/// HTTP status strings and exhausted retries are not such evidence.
class PermanentDetailFailure implements Exception {
  const PermanentDetailFailure(this.code);
  final String code;
  @override
  String toString() => 'PermanentDetailFailure($code)';
}

String classifyDetailError(Object error) =>
    error is PermanentDetailFailure ? 'failed_permanent' : 'failed_retryable';

const rebuildDetailRetryLimit = 5;
const rebuildDetailRetryLimitReason = 'rebuild_detail_retry_limit';
const rebuildDetailRetryLimitNotice =
    '신고 내용을 여러 번 가져오지 못해 잠시 멈췄어요. 잠시 뒤 [이어서 진행]을 눌러 주세요.';

typedef RebuildDetailFailure = ({
  String state,
  int consecutiveFailures,
  bool pause,
});

RebuildDetailFailure rebuildDetailFailureAfterAttempt(
  Object error, {
  required int attempts,
  int previousConsecutiveFailures = 0,
  bool loginRequired = false,
}) {
  final state = classifyDetailError(error);
  final retryable = state == 'failed_retryable';
  final consecutiveFailures = retryable ? previousConsecutiveFailures + 1 : 0;
  return (
    state: state,
    consecutiveFailures: consecutiveFailures,
    pause:
        retryable &&
        !loginRequired &&
        (consecutiveFailures >= rebuildDetailRetryLimit ||
            attempts >= rebuildDetailRetryLimit),
  );
}

/// Retired unscoped merge entry. The normal pump uses
/// mergeNormalRebuildStaging with its original authenticated transaction.
/// Preserving this signature gives old callers an explicit error, no scope
/// relabel, fake merge success or raw-writer fallback.
Future<int> mergeRebuildStaging(
  String runId, {
  CommunityStore? store,
  DatabaseExecutor? executor,
}) async {
  throw UnsupportedError('rebuild_merge_requires_original_normal_writer');
}

/// Rebuild-only checkpoint evidence, recorded AFTER the real private commit.
/// This is not a sharing observation, receipt, or permission. Ordinary saves
/// without a rebuild run add no record. A cut before checkpoint is refetched.
String rebuildPersonalCommitKey(String run, String source) =>
    'rebuild_personal_commit_v1:$run:$source';

/// Exact, host-independent spelling of one IEEE754 binary64 for the rebuild
/// proof only. canonicalJson() is the server contract's canonical JSON and
/// deliberately refuses doubles, so a wrapped single-key map keeps a REAL
/// coordinate distinct from a string column without changing that contract.
String _proofF64Hex(double value) {
  final bytes = ByteData(8)..setFloat64(0, value, Endian.big);
  final hex = StringBuffer();
  for (var i = 0; i < 8; i++) {
    hex.write(bytes.getUint8(i).toRadixString(16).padLeft(2, '0'));
  }
  return hex.toString();
}

Future<Map<String, Object?>> readRebuildPersonalCommit(
  Database personal,
  String source,
) async {
  final rows = await personal.query(
    'reports',
    where: 'ID=?',
    whereArgs: [source],
  );
  final raw = await personal.query(
    'report_detail_raw',
    columns: ['raw_sha256', 'raw_zlib', 'raw_size', 'fetched_at', 'source'],
    where: 'ID=?',
    whereArgs: [source],
  );
  if (rows.length != 1 || raw.length != 1) {
    throw StateError('rebuild_personal_commit_missing');
  }
  final r = raw.single;
  final bytes = decompressAndVerifyRawDetail(
    Uint8List.fromList((r['raw_zlib'] as List).cast<int>()),
    r['raw_sha256'] as String,
  );
  if (bytes.length != r['raw_size'] || r['source'] != 'rebuild') {
    throw StateError('rebuild_personal_raw_invalid');
  }
  return {
    'source': source,
    'personal_db': personal.path,
    'report_sha256': sha256
        .convert(
          utf8.encode(
            canonicalJson(
              rows.single.map(
                (key, value) => MapEntry(
                  key,
                  value is double ? {'f64': _proofF64Hex(value)} : value,
                ),
              ),
            ),
          ),
        )
        .toString(),
    'raw_sha256': r['raw_sha256'],
    'fetched_at': r['fetched_at'],
    'raw_source': r['source'],
  };
}

/// Detached normal pump only, inside its ORIGINAL authenticated writer tx.
/// A private completed job is never reopened or failed by this merge. Every
/// row keeps its original grant/owner/local provenance; a new grant imports 0.
Future<int> mergeNormalRebuildStaging(
  Transaction tx,
  ShareUploadScope scope,
) async {
  final rows = await tx.rawQuery(
    '''SELECT s.*,j.source_revision FROM report_latest_staging s
    JOIN rebuild_jobs job ON job.run_id=s.run_id
    JOIN source_journal j ON j.event_id=s.event_id
    WHERE job.state IN ('completed','completed_with_gaps') AND $normalJournalScope
      AND j.personal_save_state='saved' AND j.blocked_reason IS NULL
      AND j.raw_event_json IS NOT NULL
      AND NOT EXISTS(SELECT 1 FROM report_latest l JOIN source_journal current ON current.event_id=l.event_id
        WHERE l.local_dataset_id=j.local_dataset_id AND l.source_report_id=j.source_report_id
          AND current.source_revision>=j.source_revision)
      AND NOT EXISTS(SELECT 1 FROM source_journal newer WHERE newer.local_dataset_id=j.local_dataset_id
        AND newer.source_report_id=j.source_report_id AND newer.source_revision>j.source_revision)
    ORDER BY s.run_id,s.source_report_id LIMIT 20''',
    normalJournalArgs(scope),
  );
  if (rows.isEmpty) return 0;
  final generation =
      (int.tryParse(
            (await tx.query(
                      'meta',
                      columns: ['value'],
                      where: 'key=?',
                      whereArgs: ['source_generation'],
                    )).firstOrNull?['value']
                    as String? ??
                '0',
          ) ??
          0) +
      1;
  await tx.insert('meta', {
    'key': 'source_generation',
    'value': '$generation',
  }, conflictAlgorithm: ConflictAlgorithm.replace);
  for (final row in rows) {
    await tx.insert('report_latest', {
      'local_dataset_id': scope.localDatasetId,
      'source_report_id': row['source_report_id'],
      'event_id': row['event_id'],
      'payload_sha256': row['payload_sha256'],
      'eligible': row['eligible'],
      'source_generation': generation,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
  return rows.length;
}
