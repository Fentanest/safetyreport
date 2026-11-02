// M1d certificate 검증 (설계 v1 §2 + addendum v2 AD6 C-1..C-5, Q-A2 exact).
//
// 순수 함수. certificate에는 서명 필드가 없으므로 "검증"은 TLS+JWT 채널,
// 서명된 요청, 로컬 고정값 대조, 로컬 재계산, 일관성 검사의 합이다. 하나라도
// 실패하면 그 scope의 완료 표시는 0이다. 검증은 정착 tx 안에서 다시 계산한다.
library;

import 'campaign_codec.dart';
import 'manifest.dart';

final _hex64 = RegExp(r'^[0-9a-f]{64}$');
final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _utc = RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$');

/// 로컬에서 고정한 값. **응답의 어떤 필드도 이 값을 갱신하지 않는다.**
class CertContext {
  const CertContext({
    required this.accountId,
    required this.datasetKey,
    required this.generation,
    required this.manifestVersion,
    required this.runId,
    required this.manifestSha256,
    required this.totalItems,
    required this.writerEpoch,
    required this.deviceTargetSha256,
    required this.now,
  });
  final String accountId;
  final String datasetKey;
  final int generation;

  /// K에 고정된 값(== 현재 attempt fix). 응답이 준 값이 아니다 (C-2).
  final String manifestVersion;
  final String runId;

  /// 로컬 동결 판에서 재계산해 이미 저장한 값 (C-3).
  final String manifestSha256;
  final int totalItems;
  final int writerEpoch;

  /// 동결 items에서 같은 정의로 재계산한 값 (C-4). null이면 계산 불가.
  final String? deviceTargetSha256;
  final DateTime now;
}

class CertVerdict {
  const CertVerdict.ok()
      : ok = true,
        reason = null;
  const CertVerdict.fail(this.reason) : ok = false;
  final bool ok;
  final String? reason;
}

/// `{content_revision, raw_sha256, source_report_key, supplement_sha256}`
/// 배열(source_report_key 순)의 canonical SHA-256 (README target_sha256).
String deviceTargetSha256(List<CampaignItem> items) {
  final sorted = sortCampaignItemsAscii(items);
  return campaignCanonicalDigest([
    for (final i in sorted)
      {
        'content_revision': i.contentRevision,
        'raw_sha256': i.rawSha256,
        'source_report_key': i.sourceReportKey,
        'supplement_sha256': i.supplementSha256,
      },
  ]);
}

/// 한 scope의 certificate 검증. [block]은 그 scope의 블록(account: 응답
/// 최상위, device: `device` 객체) — 건수가 certificate와 정확히 같아야 한다.
CertVerdict verifyCertificate(
  Map<String, Object?> cert, {
  required String scope,
  required Map<String, Object?> block,
  required CertContext ctx,
  Map<String, Object?>? accountBlockForDevice,
}) {
  // completion.schema.json required 전체의 존재(누락은 우회가 아니라 검증 실패).
  const required = [
    'protocol',
    'certificate_id',
    'purpose',
    'account_id',
    'dataset_key',
    'campaign_generation',
    'manifest_version',
    'run_id',
    'writer_epoch',
    'target_sha256',
    'manifest_sha256',
    'status',
    'scope',
    'target_count',
    'covered_count',
    'approved_exclusion_count',
    'unresolved_count',
    'not_public_count',
    'issued_at',
    'recovery_epoch',
    'dataset_revision',
    'eligibility_revision',
  ];
  for (final f in required) {
    if (!cert.containsKey(f)) return CertVerdict.fail('missing:$f');
  }
  // 스키마 형식: 의미 검증 전에 타입·범위를 먼저 확인한다.
  final we = cert['writer_epoch'];
  if (we is! int || we < 1 || we > 9007199254740991) {
    return const CertVerdict.fail('writer_epoch_type');
  }
  final npc = cert['not_public_count'];
  if (npc is! int || npc < 0 || npc > 9007199254740991) {
    return const CertVerdict.fail('not_public_type');
  }
  final ia = cert['issued_at'];
  if (ia is! String || !_utc.hasMatch(ia) || DateTime.tryParse(ia) == null) {
    return const CertVerdict.fail('issued_at');
  }
  final re = cert['recovery_epoch'];
  if (re != null && (re is! String || !_utc.hasMatch(re))) {
    return const CertVerdict.fail('recovery_epoch');
  }
  for (final f in ['dataset_revision', 'eligibility_revision']) {
    final v = cert[f];
    if (v is! String || v.isEmpty || v.length > 80) {
      return CertVerdict.fail(f);
    }
  }
  // 신원·결합 (v1 §2.1)
  if (cert['protocol'] != 3) return const CertVerdict.fail('protocol');
  if (cert['purpose'] != 'campaign') return const CertVerdict.fail('purpose');
  final id = cert['certificate_id'];
  if (id is! String || !_uuid.hasMatch(id)) {
    return const CertVerdict.fail('certificate_id');
  }
  if (cert['account_id'] != ctx.accountId) {
    return const CertVerdict.fail('account');
  }
  if (cert['dataset_key'] != ctx.datasetKey) {
    return const CertVerdict.fail('dataset');
  }
  if (cert['campaign_generation'] != ctx.generation) {
    return const CertVerdict.fail('generation');
  }
  // C-2: 다른 attempt의 manifest_version은 어떤 범위로도 인정하지 않는다.
  if (cert['manifest_version'] != ctx.manifestVersion) {
    return const CertVerdict.fail('manifest_version');
  }
  if (cert['run_id'] != ctx.runId) return const CertVerdict.fail('run');
  // C-3: 로컬 재계산 값과 정확히 같아야 한다(응답을 신뢰하지 않음).
  if (cert['manifest_sha256'] != ctx.manifestSha256) {
    return const CertVerdict.fail('manifest_sha256');
  }
  if (cert['writer_epoch'] != ctx.writerEpoch) {
    return const CertVerdict.fail('writer_epoch');
  }
  if (cert['scope'] != scope) return const CertVerdict.fail('scope');
  final status = cert['status'];
  if (status != 'complete' && status != 'completed_with_gaps') {
    return const CertVerdict.fail('status');
  }
  // 범위 계약 (v1 §2.2)
  final t = cert['target_count'],
      c = cert['covered_count'],
      a = cert['approved_exclusion_count'],
      u = cert['unresolved_count'];
  if (t is! int || c is! int || a is! int || u is! int) {
    return const CertVerdict.fail('counts_type');
  }
  if (t != c + a + u) return const CertVerdict.fail('counts_sum');
  if (u != 0) return const CertVerdict.fail('unresolved');
  if ((status == 'completed_with_gaps') != (a > 0)) {
    return const CertVerdict.fail('gaps_status');
  }
  if (npc > c) return const CertVerdict.fail('not_public');
  for (final f in ['target_count', 'covered_count', 'approved_exclusion_count', 'unresolved_count']) {
    if (cert[f] != block[f]) return CertVerdict.fail('block_$f');
  }
  final ts = cert['target_sha256'];
  if (ts is! String || !_hex64.hasMatch(ts)) {
    return const CertVerdict.fail('target_sha256');
  }
  if (scope == 'device') {
    // C-4: device 목록은 우리가 보낸 불변 manifest. 서버가 대상을 줄여 완료를
    // 주는 경우를 막는 유일한 암호학적 근거는 로컬 재계산이다.
    if (t != ctx.totalItems) return const CertVerdict.fail('device_target_count');
    final local = ctx.deviceTargetSha256;
    if (local == null || ts != local) {
      return const CertVerdict.fail('device_target_sha256');
    }
    if (accountBlockForDevice != null) {
      final at = accountBlockForDevice['target_count'];
      if (at is int && t > at) return const CertVerdict.fail('device_gt_account');
    }
  }
  // 시각 (v1 §2.5): 미래 ±5분 초과 금지(issued_at은 필수이므로 우회 불가).
  final at = DateTime.parse(ia);
  if (at.isAfter(ctx.now.toUtc().add(const Duration(minutes: 5)))) {
    return const CertVerdict.fail('issued_at_future');
  }
  return const CertVerdict.ok();
}

/// 저장 비교용 핵심 필드 digest (같은 certificate_id의 내용 변경 감지).
String certificateContentDigest(Map<String, Object?> cert) {
  const fields = [
    'certificate_id',
    'account_id',
    'dataset_key',
    'campaign_generation',
    'manifest_version',
    'run_id',
    'writer_epoch',
    'target_sha256',
    'manifest_sha256',
    'status',
    'scope',
    'target_count',
    'covered_count',
    'approved_exclusion_count',
    'unresolved_count',
    'not_public_count',
  ];
  return campaignCanonicalDigest({for (final f in fields) f: cert[f]});
}
