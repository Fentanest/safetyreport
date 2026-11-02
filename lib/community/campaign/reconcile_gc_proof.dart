// M1d GC GR-C: device certificate의 완전한 결합 증거 (Astra `m1d-gc-rule-astra.md` §6).
//
// 증거는 (1) 정착 tx가 남긴 `cert_gc_v2:<certificate_id>` 보조 사본(22필드 전체),
// (2) 같은 attempt의 정착된 요청 K·고정 fix, (3) 같은 attempt의 동결 pages/items,
// (4) attempt binding의 사슬이 모두 맞을 때만 인정한다. compact-only 증거는 보존(legacy).
library;

import 'package:sqflite/sqflite.dart';

import '../v3/persistence.dart' show v3StateScope;
import 'campaign_codec.dart' show campaignCanonicalDigest;
import 'manifest.dart';
import 'reconcile_gc_schema.dart';
import 'reconcile_cert.dart' show certificateContentDigest, deviceTargetSha256;
import 'reconcile_gc_rules.dart';
import 'reconcile_rec_store.dart';
import 'reconcile_request.dart' show reconcileFixDigest, reconcileBodyDigest;
import 'run_key.dart';

/// completion.schema.json required 22필드 (순서 고정).
const gcCertRequiredFields = [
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

const gcCertCopyPrefix = 'cert_gc_v2:';

/// 22필드 투영. 하나라도 키가 없으면 null(보조 사본을 만들지 않는다).
Map<String, Object?>? gcCertProjection(Map<String, Object?> cert) {
  final out = <String, Object?>{};
  for (final f in gcCertRequiredFields) {
    if (!cert.containsKey(f)) return null;
    out[f] = cert[f];
  }
  return out;
}

String gcCertDigest(Map<String, Object?> projection) =>
    campaignCanonicalDigest(projection);

/// 정착 tx가 쓰는 보조 사본 본문 (device certificate 전용).
Map<String, Object?>? gcCertCopy({
  required Map<String, Object?> cert,
  required String stateScope,
  required CampaignRunKey runKey,
  required int attemptSeq,
  required String requestId,
  required String fixDigest,
  required int verifiedMs,
  required Map<String, Object?> binding,
  required String requestBodyDigest,
  required String settlementDigest,
  required Map<String, Object?> deviceCounts,
}) {
  final p = gcCertProjection(cert);
  if (p == null ||
      !isUuid(binding['connection_id']) ||
      !isUuid(binding['consent_grant_id']) ||
      !isPosInt(binding['writer_epoch']) ||
      !isHex64(requestBodyDigest) ||
      !isHex64(settlementDigest) ||
      !isGcMs(verifiedMs)) {
    return null;
  }
  for (final f in [
    'target_count',
    'covered_count',
    'approved_exclusion_count',
    'unresolved_count',
  ]) {
    if (!isNatInt(deviceCounts[f]) || deviceCounts[f] != cert[f]) return null;
  }
  return {
    'schema_version': 2,
    'verifier': 2,
    'cert': p,
    'cert_digest': gcCertDigest(p),
    'state_scope': stateScope,
    'owner': runKey.accountId,
    'dataset': runKey.datasetKey,
    'local': runKey.localDatasetId,
    'attempt_seq': attemptSeq,
    'request_id': requestId,
    'fix_digest': fixDigest,
    'verified_ms': verifiedMs,
    'binding': {
      for (final f in ['connection_id', 'consent_grant_id', 'writer_epoch'])
        f: binding[f],
    },
    'request_body_digest': requestBodyDigest,
    'settlement_digest': settlementDigest,
    'counts': {
      'target': deviceCounts['target_count'],
      'covered': deviceCounts['covered_count'],
      'excluded': deviceCounts['approved_exclusion_count'],
      'unresolved': deviceCounts['unresolved_count'],
      'not_public': cert['not_public_count'],
    },
  };
}

/// 22필드 형식·범위 검사 (§6.1). 비교 상대는 호출자가 이미 검증한 값이다.
bool gcCertFieldsValid(
  Map<String, Object?> c, {
  required DateTime now,
  required String account,
  required String dataset,
  required int generation,
  required int writerEpoch,
}) {
  for (final f in gcCertRequiredFields) {
    if (!c.containsKey(f)) return false;
  }
  if (c['protocol'] is! int || c['protocol'] != 3) return false;
  if (!isUuid(c['certificate_id'])) return false;
  if (c['purpose'] != 'campaign') return false;
  if (c['account_id'] != account || !isUuid(c['account_id'])) return false;
  if (c['dataset_key'] != dataset || !isHex64(c['dataset_key'])) return false;
  if (!isPosInt(c['campaign_generation']) ||
      c['campaign_generation'] != generation) {
    return false;
  }
  if (!isUuid(c['manifest_version']) || !isUuid(c['run_id'])) return false;
  if (!isPosInt(c['writer_epoch']) || c['writer_epoch'] != writerEpoch) {
    return false;
  }
  if (!isHex64(c['target_sha256']) || !isHex64(c['manifest_sha256'])) {
    return false;
  }
  if (c['status'] != 'complete' || c['scope'] != 'device') return false;
  final t = c['target_count'], cv = c['covered_count'];
  final ex = c['approved_exclusion_count'], un = c['unresolved_count'];
  final np = c['not_public_count'];
  if (!isNatInt(t) ||
      !isNatInt(cv) ||
      !isNatInt(ex) ||
      !isNatInt(un) ||
      !isNatInt(np)) {
    return false;
  }
  if (t != cv ||
      ex != 0 ||
      un != 0 ||
      t != (cv as int) + (ex as int) + (un as int)) {
    return false;
  }
  if ((np as int) > cv) return false;
  final issued = parseStrictUtc(c['issued_at']);
  if (issued == null ||
      issued.isAfter(now.toUtc().add(const Duration(minutes: 5)))) {
    return false;
  }
  final re = c['recovery_epoch'];
  if (re != null && parseStrictUtc(re) == null) return false;
  for (final f in ['dataset_revision', 'eligibility_revision']) {
    final v = c[f];
    if (v is! String || v.isEmpty || v.length > 80) return false;
  }
  return true;
}

/// 동결 item의 엄격 디코드: 키 존재+타입. 누락→null/double→int 변환 없음.
CampaignItem? _strictItem(Object? v) {
  if (v is! Map) return null;
  for (final f in [
    'source_report_key',
    'raw_sha256',
    'supplement_sha256',
    'content_revision',
    'state',
    'exclusion_reason',
  ]) {
    if (!v.containsKey(f)) return null;
  }
  final raw = v['raw_sha256'], supp = v['supplement_sha256'];
  final excl = v['exclusion_reason'];
  if (!isHex64(v['source_report_key']) ||
      (raw != null && !isHex64(raw)) ||
      (supp != null && !isHex64(supp)) ||
      !isPosInt(v['content_revision']) ||
      v['state'] is! String ||
      (excl != null && excl is! String)) {
    return null;
  }
  try {
    return CampaignItem(
      sourceReportKey: v['source_report_key'] as String,
      rawSha256: raw as String?,
      supplementSha256: supp as String?,
      contentRevision: v['content_revision'] as int,
      state: v['state'] as String,
      exclusionReason: excl as String?,
    );
  } on ArgumentError {
    return null;
  }
}

/// GR-C 검증. [pinned]가 있으면 그 정확한 증거(run_key/attempt_seq/certificate_id)만 다시
/// 검증한다(다른 certificate로 교체 금지). 통과하면 증거 ref(불변 digest 포함), 아니면 null.
Future<Map<String, Object?>?> verifyGrC(
  DatabaseExecutor tx,
  QuarantineTarget t,
  DateTime now, {
  Map<String, Object?>? pinned,
}) async {
  final runs = await tx.query(
    'campaign_runs',
    columns: [
      'run_key',
      'account_id',
      'dataset_key',
      'local_dataset_id',
      'generation',
      'checkpoint_json',
      'attempt_seq',
    ],
    orderBy: 'run_key',
  );
  final matching = <Map<String, Object?>>[];
  for (final r in runs) {
    final a = r['account_id'], d = r['dataset_key'], l = r['local_dataset_id'];
    final g = r['generation'];
    if (!isUuid(a) || !isHex64(d) || !isUuid(l) || !isPosInt(g)) continue;
    if (a != t.account || d != t.dataset) continue;
    if (v3StateScope(
          owner: a as String,
          dataset: d as String,
          local: l as String,
        ) !=
        t.stateScope) {
      continue;
    }
    matching.add(r);
  }
  // 소유 범위가 여러 local로 갈리면 Unknown(§2.1)
  if (matching.map((r) => r['local_dataset_id']).toSet().length > 1) {
    return null;
  }
  final rec = RecStore(tx);
  for (final r in matching) {
    final runKey = r['run_key'] as String;
    final local = r['local_dataset_id'] as String;
    final gen = r['generation'] as int;
    final expectKey = CampaignRunKey(
      accountId: t.account,
      datasetKey: t.dataset,
      localDatasetId: local,
      generation: gen,
    ).stableId;
    if (expectKey != runKey) continue;
    if (pinned != null && pinned['run_key'] != runKey) continue;
    final attempts = await tx.query(
      'campaign_attempts',
      where: 'run_key=?',
      whereArgs: [runKey],
      orderBy: 'attempt_seq',
    );
    for (final at in attempts) {
      final seq = at['attempt_seq'];
      if (!isPosInt(seq)) continue;
      if (pinned != null && pinned['attempt_seq'] != seq) continue;
      final attempt = seq as int;
      final b = _obj(at['binding_json']);
      if (b == null ||
          !isUuid(b['connection_id']) ||
          !isUuid(b['consent_grant_id']) ||
          !isPosInt(b['writer_epoch']) ||
          b['connection_id'] != t.connectionId ||
          b['consent_grant_id'] != t.consentGrantId ||
          b['writer_epoch'] != t.writerEpoch) {
        continue;
      }
      for (final key in await rec.keys(runKey, attempt, gcCertCopyPrefix)) {
        final certId = key.substring(gcCertCopyPrefix.length);
        if (pinned != null && pinned['certificate_id'] != certId) continue;
        final ref = await _verifyOne(
          tx,
          rec,
          t,
          now,
          r,
          at,
          attempt,
          local,
          gen,
          key,
          certId,
        );
        if (ref == null) continue;
        if (pinned != null &&
            (pinned.length != ref.length ||
                ref.entries.any((e) => pinned[e.key] != e.value))) {
          return null;
        }
        return ref;
      }
    }
  }
  return null;
}

Map<String, Object?>? _obj(Object? raw) =>
    raw is String ? decodeGcObject(raw).value : gcObject(raw);
CampaignManifestFix? _strictFix(Map<String, Object?> cp) {
  final version = cp['manifest_version'],
      sha = cp['manifest_sha256'],
      pages = cp['total_pages'],
      items = cp['total_items'],
      hashes = cp['page_shas'];
  if (!isUuid(version) ||
      !isHex64(sha) ||
      !isIntIn(pages, 1, 100000) ||
      !isNatInt(items) ||
      hashes is! List ||
      hashes.length != pages ||
      !hashes.every(isHex64) ||
      cp['commit_acked'] != true) {
    return null;
  }
  return CampaignManifestFix(
    manifestVersion: version as String,
    manifestSha256: sha as String,
    totalPages: pages as int,
    totalItems: items as int,
    pageShas: hashes.cast<String>(),
  );
}

Future<Map<String, Object?>?> _verifyOne(
  DatabaseExecutor tx,
  RecStore rec,
  QuarantineTarget t,
  DateTime now,
  Map<String, Object?> runRow,
  Map<String, Object?> attemptRow,
  int seq,
  String local,
  int gen,
  String copyKey,
  String certId,
) async {
  final runKey = runRow['run_key'] as String;
  if ((await readGcRecord(tx, runKey, seq, 'cert_gc_conflict:$certId')).kind !=
      GcDecodeKind.missing) {
    return null;
  }
  Map<String, Object?>? copy;
  try {
    copy = (await readGcRecord(tx, runKey, seq, copyKey)).value;
  } on FormatException {
    return null;
  }
  if (copy == null ||
      copy['schema_version'] is! int ||
      copy['schema_version'] != 2 ||
      copy['verifier'] is! int ||
      copy['verifier'] != 2 ||
      !isPosInt(copy['attempt_seq']) ||
      !isGcMs(copy['verified_ms']) ||
      !isHex64(copy['fix_digest']) ||
      !isHex64(copy['cert_digest'])) {
    return null;
  }
  final cert = copy['cert'];
  if (cert is! Map) return null;
  final c = cert.cast<String, Object?>();
  if (!gcCertFieldsValid(
    c,
    now: now,
    account: t.account,
    dataset: t.dataset,
    generation: gen,
    writerEpoch: t.writerEpoch,
  )) {
    return null;
  }
  if (copy['cert_digest'] != gcCertDigest(c) ||
      c['certificate_id'] != certId ||
      copy['state_scope'] != t.stateScope ||
      copy['owner'] != t.account ||
      copy['dataset'] != t.dataset ||
      copy['local'] != local ||
      copy['attempt_seq'] != seq) {
    return null;
  }
  final savedBinding = gcObject(copy['binding']);
  if (savedBinding == null ||
      !isUuid(savedBinding['connection_id']) ||
      savedBinding['connection_id'] != t.connectionId ||
      !isUuid(savedBinding['consent_grant_id']) ||
      savedBinding['consent_grant_id'] != t.consentGrantId ||
      !isPosInt(savedBinding['writer_epoch']) ||
      savedBinding['writer_epoch'] != t.writerEpoch ||
      !isHex64(copy['request_body_digest']) ||
      !isHex64(copy['settlement_digest'])) {
    return null;
  }
  final rid = copy['request_id'];
  if (!isUuid(rid)) return null;
  // compact 행과 일치(덮어쓰지 않은 원 정착 기록)
  final compact = (await readGcRecord(tx, runKey, seq, 'cert:device')).value;
  if (compact == null ||
      compact['certificate_id'] != certId ||
      compact['content_digest'] != certificateContentDigest(c) ||
      compact['target_sha256'] != c['target_sha256'] ||
      compact['manifest_version'] != c['manifest_version'] ||
      compact['status'] != 'complete' ||
      compact['request_id'] != rid ||
      !isGcMs(compact['verified_ms']) ||
      compact['verified_ms'] != copy['verified_ms']) {
    return null;
  }
  // 같은 정상 정착의 device 완료 기록
  final dev = (await readGcRecord(tx, runKey, seq, 'scope:device')).value;
  if (dev == null || dev['done'] != true) return null;
  // 고정 fix: archived attempt면 그 불변 checkpoint, 아니면 run checkpoint
  final archived = attemptRow['archived_checkpoint_json'];
  if (!{'open', 'closed'}.contains(attemptRow['state']) ||
      (attemptRow['state'] == 'closed' && archived is! String) ||
      (attemptRow['state'] == 'open' &&
          (archived != null ||
              !isPosInt(runRow['attempt_seq']) ||
              runRow['attempt_seq'] != seq))) {
    return null;
  }
  final cp = _obj(archived ?? runRow['checkpoint_json']);
  if (cp == null) return null;
  final fix = _strictFix(cp);
  if (fix == null ||
      fix.manifestVersion != c['manifest_version'] ||
      fix.manifestSha256 != c['manifest_sha256'] ||
      fix.totalItems != c['target_count'] ||
      fix.pageShas.length != fix.totalPages) {
    return null;
  }
  // 이 certificate를 검증한 정확한 요청
  final kr = (await readGcRecord(tx, runKey, seq, 'req:$rid')).value;
  final body = gcObject(kr?['canonical_body']);
  final counts = gcObject(copy['counts']);
  if (kr == null ||
      body == null ||
      !gcSchemaValid('reconcile-request.schema.json', body) ||
      !{
        'run_key',
        'attempt_seq',
        'request_id',
        'sequence',
        'session_id',
        'cursor',
        'manifest_version',
        'fix_digest',
        'run_id',
        'canonical_body',
        'body_digest',
        'created_ms',
        'phase',
        'phase_ms',
        'phase_digest',
        'trav_id',
        'device_only',
      }.every(kr.containsKey) ||
      kr['device_only'] is! bool ||
      (kr['trav_id'] != null &&
          (kr['trav_id'] is! String || (kr['trav_id'] as String).isEmpty)) ||
      kr['run_key'] != runKey ||
      !isPosInt(kr['attempt_seq']) ||
      kr['attempt_seq'] != seq ||
      kr['request_id'] != rid ||
      kr['phase'] != 'settled' ||
      !isHex64(kr['phase_digest']) ||
      !isGcMs(kr['created_ms']) ||
      !isGcMs(kr['phase_ms']) ||
      kr['phase_ms'] != copy['verified_ms'] ||
      (kr['created_ms'] as int) > (kr['phase_ms'] as int) ||
      (copy['verified_ms'] as int) > now.millisecondsSinceEpoch + 300000 ||
      !isPosInt(kr['sequence']) ||
      kr['sequence'] != body['sequence'] ||
      kr['session_id'] != body['session_id'] ||
      !kr.containsKey('cursor') ||
      kr['cursor'] != body['cursor'] ||
      !isUuid(kr['manifest_version']) ||
      kr['manifest_version'] != c['manifest_version'] ||
      !isUuid(kr['run_id']) ||
      kr['run_id'] != c['run_id'] ||
      !isHex64(kr['fix_digest']) ||
      kr['fix_digest'] != reconcileFixDigest(fix) ||
      copy['fix_digest'] != kr['fix_digest'] ||
      !isHex64(kr['body_digest']) ||
      kr['body_digest'] != reconcileBodyDigest(body) ||
      kr['body_digest'] != copy['request_body_digest'] ||
      kr['phase_digest'] != copy['settlement_digest'] ||
      body['request_id'] != rid ||
      body['purpose'] != 'campaign' ||
      body['account_id'] != t.account ||
      body['dataset_key'] != t.dataset ||
      body['connection_id'] != t.connectionId ||
      body['consent_grant_id'] != t.consentGrantId ||
      body['writer_epoch'] != t.writerEpoch ||
      body['campaign_generation'] != gen ||
      body['manifest_version'] != fix.manifestVersion ||
      body['run_id'] != c['run_id'] ||
      body['total_pages'] != fix.totalPages ||
      body['total_items'] != fix.totalItems ||
      body['manifest_sha256'] != fix.manifestSha256 ||
      (cp.containsKey('run_id') && cp['run_id'] != body['run_id']) ||
      counts == null) {
    return null;
  }
  for (final pair in {
    'target': 'target_count',
    'covered': 'covered_count',
    'excluded': 'approved_exclusion_count',
    'unresolved': 'unresolved_count',
    'not_public': 'not_public_count',
  }.entries) {
    if (!isNatInt(counts[pair.key]) || counts[pair.key] != c[pair.value]) {
      return null;
    }
  }
  if (!gcCertFieldsValid(
    c,
    now: DateTime.fromMillisecondsSinceEpoch(
      copy['verified_ms'] as int,
      isUtc: true,
    ),
    account: t.account,
    dataset: t.dataset,
    generation: gen,
    writerEpoch: t.writerEpoch,
  )) {
    return null;
  }
  // 동결 pages/items
  final pages = await tx.query(
    'campaign_attempt_items',
    where: 'run_key=? AND attempt_seq=?',
    whereArgs: [runKey, seq],
    orderBy: 'page_idx',
  );
  if (pages.length != fix.totalPages) return null;
  final all = <CampaignItem>[];
  for (var i = 0; i < pages.length; i++) {
    if (!isNatInt(pages[i]['page_idx']) ||
        pages[i]['page_idx'] != i ||
        pages[i]['run_key'] != runKey ||
        !isPosInt(pages[i]['attempt_seq']) ||
        pages[i]['attempt_seq'] != seq) {
      return null;
    }
    final Object? decoded;
    try {
      decoded = strictGcJson(pages[i]['items_json'] as String);
    } on FormatException {
      return null;
    }
    if (decoded is! List) return null;
    final pageItems = <CampaignItem>[];
    for (final e in decoded) {
      final it = _strictItem(e);
      if (it == null) return null;
      pageItems.add(it);
    }
    if (campaignPageSha(pageItems) != fix.pageShas[i]) return null;
    all.addAll(pageItems);
  }
  if (all.length != fix.totalItems) return null;
  for (var i = 1; i < all.length; i++) {
    if (all[i - 1].sourceReportKey.compareTo(all[i].sourceReportKey) >= 0) {
      return null;
    }
  }
  if (campaignManifestSha(all) != fix.manifestSha256) return null;
  if (deviceTargetSha256(all) != c['target_sha256']) return null;
  // T의 네 값이 **한 item**에 함께 존재
  final contains = all.any(
    (i) =>
        i.sourceReportKey == t.sourceKey &&
        i.contentRevision == t.sourceRevision &&
        i.rawSha256 == t.rawSha256 &&
        i.supplementSha256 == t.supplementSha256,
  );
  if (!contains) return null;
  return {
    'run_key': runKey,
    'attempt_seq': seq,
    'request_id': rid,
    'certificate_id': certId,
    'cert_digest': copy['cert_digest'],
    'copy_digest': campaignCanonicalDigest(copy),
    'manifest_version': c['manifest_version'],
    'manifest_sha256': c['manifest_sha256'],
    'target_sha256': c['target_sha256'],
    'local': local,
  };
}
