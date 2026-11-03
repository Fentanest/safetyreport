// M1d reconcile 요청 본문·서명 (reconcile-request.schema.json 21필드).
//
// 모든 값은 로컬 고정값(run key·snapshot·session binding·manifest fix·cursor)에서
// 온다. 서명 canonical 바이트는 K에 write-ahead로 영속하므로 ResendExact는
// 새 서명 없이 같은 바이트를 보낸다.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../v3/wire.dart' show p1363FromDer;
import 'campaign_codec.dart';
import 'manifest.dart';
import 'run_key.dart';

/// manifest fix의 digest (정착 때 K와 다시 비교).
String reconcileFixDigest(CampaignManifestFix fix) => campaignCanonicalDigest({
      'manifest_version': fix.manifestVersion,
      'total_pages': fix.totalPages,
      'total_items': fix.totalItems,
      'manifest_sha256': fix.manifestSha256,
    });

Map<String, Object?> buildReconcileBody({
  required Map<String, Object?> sessionScope,
  required CampaignRunKey key,
  required String runId,
  required CampaignManifestFix fix,
  required String? cursor,
  required int sequence,
  required String requestId,
  // D90: own account_upload.revision (decimal string) signed with the body.
  String accountControlRevision = '0',
}) =>
    {
      'protocol': 3,
      'contract': 'community-ingest-v3',
      'request_id': requestId,
      'account_control_revision': accountControlRevision,
      'purpose': 'campaign',
      'session_id': sessionScope['session_id'],
      'key_id': sessionScope['key_id'],
      'account_id': key.accountId,
      'dataset_key': key.datasetKey,
      'connection_id': sessionScope['connection_id'],
      'consent_grant_id': sessionScope['consent_grant_id'],
      'consent_epoch': sessionScope['consent_epoch'],
      'writer_epoch': sessionScope['writer_epoch'],
      'sequence': sequence,
      'campaign_generation': key.generation,
      'manifest_version': fix.manifestVersion,
      'run_id': runId,
      'total_pages': fix.totalPages,
      'total_items': fix.totalItems,
      'manifest_sha256': fix.manifestSha256,
      'cursor': cursor,
    };

/// 서명: device 서명 DER → P1363 → base64url(패딩 없음) (M1c `_signBody`와 같은 계약).
Future<Map<String, Object?>> signReconcileBody(
  Map<String, Object?> body,
  Future<List<int>> Function(List<int>) sign,
) async {
  final sig = p1363FromDer(
      await sign(campaignSigningBytes(campaignReconcileRoute, body)));
  final encoded = base64Url.encode(sig).replaceAll('=', '');
  return {...body, 'signature': encoded};
}

/// write-ahead용 본문 digest (서명 포함 전체의 sha256).
String reconcileBodyDigest(Map<String, Object?> signedBody) =>
    sha256.convert(utf8.encode(campaignCanonicalDigest(signedBody))).toString();
