import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../capture/community_capture.dart' show personalCaptureCommitKey;
import '../capture/raw_ingest.dart';
import 'normal_observation.dart';

/// Shared exact data check; it grants no sharing or native authority.
Future<bool> matchesPersonalObservation(
  DatabaseExecutor personal,
  NormalObservation observation, {
  required String localDatasetId,
  bool exactSave = false,
}) async {
  // Body verification/decompression already happened OUTSIDE the writer.
  // Recheck its small stored hash + supplement source fields before publish.
  final raw = await personal.query(
    'report_detail_raw',
    columns: ['raw_sha256', 'fetched_at', 'source'],
    where: 'ID=?',
    whereArgs: [observation.sourceId],
  );
  final report = await personal.query(
    'reports',
    where: 'ID=?',
    whereArgs: [observation.sourceId],
  );
  if (raw.isEmpty ||
      report.isEmpty ||
      raw.single['raw_sha256'] != observation.rawSha ||
      (exactSave &&
          (raw.single['fetched_at'] != observation.fetchedAt ||
              raw.single['source'] != observation.rawSource))) {
    return false;
  }
  if (exactSave) {
    final rows = await personal.query(
      'sync_meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [personalCaptureCommitKey(observation.sourceId)],
    );
    if (rows.isEmpty) return false;
    final Object? witness;
    try {
      witness = jsonDecode(rows.single['value'] as String);
    } on FormatException {
      return false;
    }
    if (witness is! Map ||
        witness['local_dataset_id'] != localDatasetId ||
        witness['event_id'] != observation.eventId) {
      return false;
    }
  }
  return rawSnapshot(
        '{"result":{}}',
        '',
        '',
        report.single,
      )['supplement_sha256'] ==
      observation.supplementSha;
}
