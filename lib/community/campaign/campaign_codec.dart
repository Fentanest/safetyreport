// Campaign signing codec skeleton (A2-2, stage 1).
//
// Wraps the shared community-canonical-v3 codec for campaign routes
// (/campaign/manifest, /campaign/manifest/commit, /campaign/reconcile)
// without any HTTP. Signature generation with the device key and route
// transport stay in the A2 integration stage (W1 R2 later, muse-mobile
// owner for envelope fields).
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../v3/canonical.dart';
import '../v3/wire.dart' show p1363FromDer;

const campaignManifestRoute = '/community-ingest-v3/campaign/manifest';
const campaignCommitRoute = '/community-ingest-v3/campaign/manifest/commit';
const campaignReconcileRoute = '/community-ingest-v3/campaign/reconcile';

const _allowedRoutes = {
  campaignManifestRoute,
  campaignCommitRoute,
  campaignReconcileRoute,
};

/// Canonical signing bytes for a campaign request body (signature excluded).
List<int> campaignSigningBytes(String route, Map<String, Object?> body) {
  if (!_allowedRoutes.contains(route)) {
    throw const FormatException('signature_route_invalid');
  }
  return signingBytes('POST', route, body);
}

/// Request digest = sha256 hex of the signing bytes.
String campaignDigest(String route, Map<String, Object?> body) =>
    sha256.convert(campaignSigningBytes(route, body)).toString();

/// Wire signature shape: r||s P-1363 64 bytes as base64url without padding
/// (86 chars).
bool isValidCampaignSignatureString(String signature) =>
    RegExp(r'^[A-Za-z0-9_-]{86}$').hasMatch(signature);

/// Strict DER -> P-1363 conversion shared with the v3 lane.
List<int> campaignP1363FromDer(List<int> der) => p1363FromDer(der);

/// Canonical digest of a JSON-compatible value (page / manifest hashing).
String campaignCanonicalDigest(Object? value) =>
    sha256.convert(utf8.encode(canonicalV3(value))).toString();
