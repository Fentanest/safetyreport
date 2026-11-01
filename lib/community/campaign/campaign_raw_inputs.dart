// Campaign ingest envelope 입력 (V3 lane raw event 모양).
//
// 같은 board에서는 항상 같은 바이트가 나와 event_id가 안정적이다.
// rawSha256이 없는 항목(미해결)은 envelope에 싣지 않는다. manifest가
// 전체 board를 coverage로 주장하고, reconcile(M1d)이 미해결을 판정한다.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../v3/canonical.dart';
import 'manifest.dart';

List<Map<String, Object?>> campaignRawInputs(List<CampaignItem> sorted) {
  final out = <Map<String, Object?>>[];
  for (final item in sorted) {
    if (item.rawSha256 == null) continue;
    final body = canonicalV3(item.toJson());
    final bytes = utf8.encode(body);
    out.add({
      'source_report_id': 'campaign:${item.sourceReportKey}',
      'raw': {
        'body': body,
        'size': bytes.length,
        'sha256': sha256.convert(bytes).toString(),
      },
      'supplement_sha256': item.supplementSha256 ??
          sha256.convert(utf8.encode('')).toString(),
    });
  }
  return out;
}
