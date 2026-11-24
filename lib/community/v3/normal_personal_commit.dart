import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import '../capture/community_capture.dart' show personalCaptureCommitKey;
import '../capture/raw_ingest.dart';
import '../upload/share_upload_service.dart';
import 'normal_observation.dart';

/// Shared exact data check; it grants no sharing or native authority.
Future<bool> matchesPersonalObservation(
  DatabaseExecutor personal,
  NormalObservation observation, {
  required DatabaseExecutor journal,
  required ShareUploadScope scope,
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
  final metadata = observation.rawMetadata;
  if (raw.isEmpty ||
      report.isEmpty ||
      raw.single['raw_sha256'] != observation.rawSha ||
      (exactSave &&
          (metadata == null ||
              raw.single['fetched_at'] != metadata.fetchedAt ||
              raw.single['source'] != metadata.source))) {
    return false;
  }
  if (exactSave || observation.isCompact) {
    final rows = await personal.query(
      'sync_meta',
      columns: ['value'],
      where: 'key=?',
      whereArgs: [personalCaptureCommitKey(observation.sourceId)],
    );
    // Legacy saved observations predate personal commit witnesses. The
    // original scoped journal and both verified hashes are their evidence.
    if (rows.isEmpty) {
      if (exactSave) return false;
    } else {
      final encoded = rows.single['value'];
      if (encoded is! String) return false;
      final Object? witness;
      try {
        witness = jsonDecode(encoded);
      } on FormatException {
        return false;
      }
      if (witness is! Map ||
          witness['local_dataset_id'] != scope.localDatasetId) {
        return false;
      }
      final eventId = witness['event_id'];
      if (eventId is! String ||
          (exactSave && eventId != observation.eventId) ||
          (observation.isCompact &&
              !await matchesNormalJournalLineage(
                journal,
                scope,
                observation,
                eventId,
                requireSavedOrigin: true,
              ))) {
        return false;
      }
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
