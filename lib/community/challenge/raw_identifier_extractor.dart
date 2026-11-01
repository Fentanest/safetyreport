/// Raw identifier extractor for the A2-3 challenge (plan §7 W2).
///
/// Pure. It never uses the Report parser, never normalizes (no NFKC, no
/// trimming, no zero stripping, hyphens untouched) and never fills a missing
/// field from a request id or list row. Only the server normalizes
/// (`contracts/community-ingest-v3/challenge-comparator.md`). A missing,
/// ambiguous or oversize field is `null`, which the server treats as
/// "cannot compare" and never as a mismatch.
library;

/// Version string sent as `extracted.extractor_version`. The server must list
/// it in its supported extractor versions before an issued baseline can use it.
const challengeRawExtractorVersion = 'challenge-raw-extractor-1';

/// Wire limit of `internal_id`, `report_number`, `first_reported_at`.
const challengeIdentifierMaxLength = 80;

class RawChallengeIdentifiers {
  const RawChallengeIdentifiers({
    required this.internalId,
    required this.reportNumber,
    required this.firstReportedAt,
    this.extractorVersion = challengeRawExtractorVersion,
    this.source = 'app_detail',
  });

  final String? internalId;
  final String? reportNumber;
  final String? firstReportedAt;
  final String extractorVersion;
  final String source;

  /// True when neither identity field was found. The caller should report the
  /// target as `inconclusive` instead of claiming a fetched detail.
  bool get hasNoIdentity => internalId == null && reportNumber == null;

  /// `challenge-response.schema.json` `responses[].extracted`.
  Map<String, Object?> toExtracted() => {
    'internal_id': internalId,
    'report_number': reportNumber,
    'first_reported_at': firstReportedAt,
    'extractor_version': extractorVersion,
    'source': source,
    'values_from_response': true,
  };
}

/// Known asymmetries with the server baseline (095905:417-419), all of which
/// can only end in `inconclusive`, never in a mismatch (pinned by tests):
///  * `C_NO` and `cNo` both present and different: the server uses `C_NO`
///    (coalesce), we send null.
///  * auxiliary date: the server reads `C_DATE` only, we also read `cDate`
///    (informational, never decides).
///  * a JSON number that is not an integer: the server reads its text, we send
///    null.
///
/// [decoded] is the already JSON-decoded original detail response. Values are
/// read from `result` only (the same place the server reads its baseline).
RawChallengeIdentifiers extractRawChallengeIdentifiers(
  Object? decoded, {
  String source = 'app_detail',
}) {
  final root = decoded is Map ? decoded : const <Object?, Object?>{};
  final result = root['result'] is Map ? root['result'] as Map : const {};
  return RawChallengeIdentifiers(
    internalId: _field(result, 'C_NO', 'cNo'),
    reportNumber: _field(result, 'STTEMNT_NO', 'sttemntNo'),
    firstReportedAt: _field(result, 'C_DATE', 'cDate'),
    source: source,
  );
}

String? _field(Map result, String upper, String camel) {
  final a = _raw(result[upper]);
  final b = _raw(result[camel]);
  if (a != null && b != null && a != b) return null; // ambiguous: do not guess
  return a ?? b;
}

String? _raw(Object? value) {
  final String text;
  if (value is String) {
    text = value;
  } else if (value is int) {
    text = value.toString();
  } else {
    return null; // null, bool, double, list, map: not an identifier
  }
  if (text.isEmpty || text.length > challengeIdentifierMaxLength) return null;
  return text;
}
