import 'dart:convert';

import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/community/sharing/sharing_assembly.dart';

/// Seeds a stored row from the older recorder for tests of its consumers.
Future<void> seedCaptureOrigin({
  required CommunityStore store,
  required ShareUploadScope scope,
  String? contributorFingerprint,
  String? connectionId,
  int? writerEpoch,
}) async {
  await store.setMeta(
    localCaptureOriginMetaKey,
    jsonEncode({
      'grant_id': scope.consentGrantId,
      'owner_id': scope.ownerId,
      'dataset_key': scope.datasetKey,
      'local_dataset_id': scope.localDatasetId,
      'db_incarnation': await store.meta('db_incarnation'),
      'revocation_revision': await readStoredRevocationRevision(store.db),
      'recorded_at': isoUtc(DateTime.now()),
      'contributor_fingerprint': ?contributorFingerprint,
      'connection_id': ?connectionId,
      'writer_epoch': ?writerEpoch,
    }),
  );
}
