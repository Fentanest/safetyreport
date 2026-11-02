// M1d GC 적격 판정 정본 (Astra `reports/m1d-gc-rule-astra.md` §2~§5, §8)의 순수 판정기.
//
// 원칙: 비교 전에 **필드 존재와 타입**을 먼저 확정한다. `null==null`, 빈 문자열끼리 일치,
// 숫자 변환, 기본값 보충으로 증거를 만들지 않는다. 판정 불가(unknown)는 false가 아니라
// **미해결 보존**이다. 이 파일은 DB를 읽기만 하고 아무것도 쓰지 않는다.
library;

import 'dart:convert';
import 'reconcile_gc_decode.dart';
import 'reconcile_gc_schema.dart';
export 'reconcile_gc_decode.dart';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../v3/persistence.dart' show quarantineGuardKey;
import '../v3/source_queue.dart' show v3SourceIdentity;
import '../v3/wire.dart' show v3Hash, v3SourceKey;
import 'campaign_codec.dart' show campaignCanonicalDigest;

const gcStateTable = 'v3_client_state';
const int _maxSafeInt = 9007199254740991;

final _hex64Re = RegExp(r'^[0-9a-f]{64}$');
final _uuidRe = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _uuid4Re = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _sourceIdRe = RegExp(r'^[0-9A-Za-z_-]{1,40}$');
final _utcRe = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(\.\d{1,6})?Z$',
);

bool isHex64(Object? v) => v is String && _hex64Re.hasMatch(v);
bool isUuid(Object? v) => v is String && _uuidRe.hasMatch(v);
bool isUuid4(Object? v) => v is String && _uuid4Re.hasMatch(v);
bool isSourceId(Object? v) => v is String && _sourceIdRe.hasMatch(v);

/// int만 허용(bool·double·문자열 거절). 범위 밖이면 false.
bool isIntIn(Object? v, int min, int max) => v is int && v >= min && v <= max;
bool isPosInt(Object? v) => isIntIn(v, 1, _maxSafeInt);
bool isNatInt(Object? v) => isIntIn(v, 0, _maxSafeInt);

/// 고정 schema의 Z 시각 + 실제 달력/시각 유효성(정규화로 잘못된 날짜를 승인하지 않는다).
DateTime? parseStrictUtc(Object? v) {
  if (v is! String) return null;
  final m = _utcRe.firstMatch(v);
  if (m == null) return null;
  final y = int.parse(m[1]!), mo = int.parse(m[2]!), d = int.parse(m[3]!);
  final h = int.parse(m[4]!), mi = int.parse(m[5]!), s = int.parse(m[6]!);
  if (mo < 1 || mo > 12 || d < 1 || h > 23 || mi > 59 || s > 59) return null;
  final t = DateTime.utc(y, mo, d, h, mi, s);
  if (t.year != y || t.month != mo || t.day != d) return null;
  return DateTime.parse(v);
}

/// 로컬 queue scope codec(고정 생산자): `${owner}/${dataset}/${local}`.
String queueScopeOf(String account, String dataset, String local) =>
    '$account/$dataset/$local';

/// 격리 원본 K의 완전한 정체성 T(K) (§3).
class QuarantineTarget {
  const QuarantineTarget({
    required this.stateScope,
    required this.eventId,
    required this.account,
    required this.dataset,
    required this.connectionId,
    required this.consentGrantId,
    required this.writerEpoch,
    required this.sourceReportId,
    required this.sourceRevision,
    required this.rawSha256,
    required this.supplementSha256,
    required this.payloadDigest,
    required this.qbatchBytes,
  });
  final String stateScope, eventId, account, dataset;
  final String connectionId, consentGrantId;
  final int writerEpoch;
  final String sourceReportId;
  final int sourceRevision;
  final String rawSha256, supplementSha256;
  final String payloadDigest;
  final int qbatchBytes;

  String get sourceKey => v3SourceKey(sourceReportId);

  /// 기대 identity: 링크의 identity는 이 값과 정확히 같아야 한다.
  String get identity => v3SourceIdentity(
    sourceId: sourceReportId,
    state: 'ready',
    rawSha256: rawSha256,
    supplementSha256: supplementSha256,
  );

  Map<String, Object?> tupleJson(String local) => {
    'state_scope': stateScope,
    'owner': account,
    'dataset': dataset,
    'local': local,
    'connection_id': connectionId,
    'consent_grant_id': consentGrantId,
    'writer_epoch': writerEpoch,
    'source_report_key': sourceKey,
    'content_revision': sourceRevision,
    'raw_sha256': rawSha256,
    'supplement_sha256': supplementSha256,
  };

  /// 전체 T로 만든 digest. content 4필드만의 부분 digest와 다르다.
  String tupleDigestV2(String local) =>
      campaignCanonicalDigest({'version': 2, ...tupleJson(local)});
}

/// 저장된 qbatch 원문 bytes와 marker에서 T(K)를 검증해 만든다. 하나라도 어긋나면 null.
QuarantineTarget? decodeQuarantineTarget({
  required String stateScope,
  required String eventId,
  required String qbatchRaw,
  required String? markerRaw,
}) {
  if (!isHex64(stateScope) || !isUuid4(eventId)) return null;
  final Object? qb;
  final Object? marker;
  try {
    qb = strictGcJson(qbatchRaw);
    marker = markerRaw == null ? null : strictGcJson(markerRaw);
  } on FormatException {
    return null;
  }
  if (qb is! Map || marker is! Map) return null;
  final account = qb['account_id'], dataset = qb['dataset_key'];
  final conn = qb['connection_id'], grant = qb['consent_grant_id'];
  final epoch = qb['writer_epoch'];
  if (!isUuid(account) ||
      !isHex64(dataset) ||
      !isUuid(conn) ||
      !isUuid(grant) ||
      !isPosInt(epoch)) {
    return null;
  }
  final events = qb['events'];
  if (events is! List || events.length != 1 || events.single is! Map) {
    return null;
  }
  final e = events.single as Map;
  final sid = e['source_report_id'], rev = e['source_revision'];
  if (!validGcEvent(e) ||
      !isPosInt(e['writer_epoch']) ||
      e['event_id'] != eventId ||
      !isSourceId(sid) ||
      !isPosInt(rev) ||
      e['writer_epoch'] != epoch) {
    return null;
  }
  final raw = e['raw'];
  if (raw is! Map) return null;
  final body = raw['body'], rawSha = raw['sha256'], size = raw['size'];
  if (body is! String || !isHex64(rawSha) || !isPosInt(size)) return null;
  final bytes = utf8.encode(body);
  if (bytes.length != size || sha256.convert(bytes).toString() != rawSha) {
    return null;
  }
  final supp = e['supplement'];
  final suppSha = e['supplement_sha256'];
  if (supp is! Map || !isHex64(suppSha) || v3Hash(supp) != suppSha) return null;
  // marker는 qbatch/event와 정확히 일치(빈 값·불명 binding은 보존).
  if (!isSourceId(marker['source_report_id']) ||
      !isHex64(marker['raw_sha256']) ||
      !isHex64(marker['supplement_sha256']) ||
      !isUuid(marker['connection_id']) ||
      !isUuid(marker['consent_grant_id']) ||
      !isPosInt(marker['writer_epoch']) ||
      marker['source_report_id'] != sid ||
      marker['raw_sha256'] != rawSha ||
      marker['supplement_sha256'] != suppSha ||
      marker['connection_id'] != conn ||
      marker['consent_grant_id'] != grant ||
      marker['writer_epoch'] != epoch) {
    return null;
  }
  return QuarantineTarget(
    stateScope: stateScope,
    eventId: eventId,
    account: account as String,
    dataset: dataset as String,
    connectionId: conn as String,
    consentGrantId: grant as String,
    writerEpoch: epoch as int,
    sourceReportId: sid as String,
    sourceRevision: rev as int,
    rawSha256: rawSha as String,
    supplementSha256: suppSha as String,
    payloadDigest: sha256.convert(utf8.encode(qbatchRaw)).toString(),
    qbatchBytes: utf8.encode(qbatchRaw).length,
  );
}

// ---- 참조 판정 (§4) ---------------------------------------------------------------

enum RefVerdict {
  noReference,
  released,
  notRelevant,
  unresolved,
  unknown,
  scanIncomplete,
}

extension RefVerdictX on RefVerdict {
  bool get clear =>
      this == RefVerdict.noReference ||
      this == RefVerdict.released ||
      this == RefVerdict.notRelevant;
}

Map<String, Object?>? _obj(String raw) => decodeGcObject(raw).value;

/// Fixed event schema plus raw text integrity (original UTF8 bytes, not reserialization).
bool validGcEvent(Object? value) {
  if (!gcSchemaValid('event.schema.json', value) || value is! Map) return false;
  if (parseStrictUtc(value['captured_at']) == null) return false;
  final raw = value['raw'] as Map;
  final text = raw['body'] as String;
  final bytes = utf8.encode(text);
  if (bytes.length != raw['size'] ||
      bytes.length > 1048576 ||
      sha256.convert(bytes).toString() != raw['sha256']) {
    return false;
  }
  try {
    final body = strictGcJson(text);
    if (body is! Map || body['result'] is! Map) return false;
  } on FormatException {
    return false;
  }
  return v3Hash(value['supplement']) == value['supplement_sha256'] &&
      (!value.containsKey('client_observation') ||
          v3Hash(value['client_observation']) ==
              value['client_observation_sha256']);
}

bool validGcOwner(QuarantineTarget t, String local) =>
    isUuid(t.account) &&
    isHex64(t.dataset) &&
    isUuid(local) &&
    v3Hash({'owner': t.account, 'dataset': t.dataset, 'local': local}) ==
        t.stateScope;

/// Typed compact producer tracking/ACK; publication is a separate GR-N predicate.
Map<String, Object?>? validGcTracking(
  Map<String, Object?> m,
  QuarantineTarget t,
  String id, {
  bool normal = false,
}) {
  final e = gcObject(m['event']),
      b = gcObject(m['binding']),
      ack = gcObject(m['ack']);
  if (!isUuid4(id) ||
      m['event_id'] != id ||
      e == null ||
      e['event_id'] != id ||
      !isSourceId(e['source_report_id']) ||
      !isPosInt(e['source_revision']) ||
      e['source_report_id'] != t.sourceReportId ||
      e['source_revision'] != t.sourceRevision ||
      gcObject(e['raw'])?['sha256'] != t.rawSha256 ||
      !isHex64(gcObject(e['raw'])?['sha256']) ||
      e['supplement_sha256'] != t.supplementSha256 ||
      !isHex64(e['supplement_sha256']) ||
      !isUuid(m['account_id']) ||
      m['account_id'] != t.account ||
      !isHex64(m['dataset_key']) ||
      m['dataset_key'] != t.dataset ||
      b == null ||
      !isUuid(b['connection_id']) ||
      !isUuid(b['consent_grant_id']) ||
      !isPosInt(b['writer_epoch']) ||
      b['connection_id'] != t.connectionId ||
      b['consent_grant_id'] != t.consentGrantId ||
      b['writer_epoch'] != t.writerEpoch ||
      !isUuid(m['request_id']) ||
      !isHex64(m['request_digest']) ||
      ack == null ||
      ack['protocol'] is! int ||
      ack['protocol'] != 3 ||
      !isUuid(ack['request_id']) ||
      ack['request_id'] != m['request_id'] ||
      !isHex64(ack['request_digest']) ||
      ack['request_digest'] != m['request_digest']) {
    return null;
  }
  if (normal &&
      (m['purpose'] != 'upload' ||
          !m.containsKey('head_namespace') ||
          m['head_namespace'] != '')) {
    return null;
  }
  if ((e['raw'] as Map).containsKey('body') && !validGcEvent(e)) return null;
  final results = ack['results'];
  if (results is! List || results.length != 1) return null;
  final result = gcObject(results.single),
      content = gcObject(gcObject(results.single)?['content']);
  if (result == null ||
      result['event_id'] != id ||
      !isUuid(result['receipt_id']) ||
      result['durable'] != true ||
      result['attested'] is! bool ||
      (normal && result['attested'] != true) ||
      !{
        'stored',
        'duplicate',
        'attestation_promoted',
      }.contains(result['status']) ||
      content == null ||
      !isHex64(content['source_report_key']) ||
      content['source_report_key'] != t.sourceKey ||
      !isPosInt(content['content_revision']) ||
      content['content_revision'] != t.sourceRevision ||
      !isHex64(content['raw_sha256']) ||
      content['raw_sha256'] != t.rawSha256 ||
      !isHex64(content['supplement_sha256']) ||
      content['supplement_sha256'] != t.supplementSha256) {
    return null;
  }
  return result;
}

/// 디코드 결과: 필수 필드·타입을 통과한 값만 담는다. 하나라도 어긋나면 null.
class _Link {
  _Link(
    this.scope,
    this.itemId,
    this.identity,
    this.sourceId,
    this.state,
    this.eventId,
    this.revision,
  );
  final String scope, itemId, identity, sourceId, state, eventId;
  final int revision;
}

_Link? _decodeLink(Map<String, Object?> m) {
  final s = m['scope'],
      i = m['item_id'],
      id = m['identity'],
      src = m['source_id'];
  final st = m['state'], ev = m['event_id'], rev = m['source_revision'];
  if (s is! String ||
      s.isEmpty ||
      !isUuid4(i) ||
      !isHex64(id) ||
      !isSourceId(src) ||
      st != 'ready' ||
      !isUuid4(ev) ||
      !isPosInt(rev)) {
    return null;
  }
  return _Link(
    s,
    i as String,
    id as String,
    src as String,
    st as String,
    ev as String,
    rev as int,
  );
}

class _Settle {
  _Settle(
    this.scope,
    this.itemId,
    this.identity,
    this.sourceId,
    this.state,
    this.eventId,
    this.kind,
    this.reference,
  );
  final String scope,
      itemId,
      identity,
      sourceId,
      state,
      eventId,
      kind,
      reference;
}

/// 자기 event 정착(ready) 형식. `event_id=''` source-final variant는 별도 [_isSourceFinal].
_Settle? _decodeSettlement(Map<String, Object?> m) {
  final s = m['scope'],
      i = m['item_id'],
      id = m['identity'],
      src = m['source_id'];
  final st = m['state'],
      ev = m['event_id'],
      kind = m['kind'],
      ref = m['reference'];
  if (s is! String ||
      s.isEmpty ||
      !isUuid4(i) ||
      !isHex64(id) ||
      !isSourceId(src) ||
      st != 'ready' ||
      !isUuid4(ev) ||
      kind is! String ||
      !{'delivered', 'quarantinedDurable', 'finalNonDelivery'}.contains(kind) ||
      ref is! String ||
      ref.isEmpty) {
    return null;
  }
  return _Settle(
    s,
    i as String,
    id as String,
    src as String,
    st as String,
    ev as String,
    kind,
    ref,
  );
}

/// 완전한 source-final variant인가(= K와 무관한 정상 non-ready 큐 기록).
bool _isSourceFinal(Map<String, Object?> m, String keySuffix) {
  final s = m['scope'],
      i = m['item_id'],
      id = m['identity'],
      src = m['source_id'];
  const finals = {'missing', 'corrupt', 'unsupported', 'raw_too_large'};
  final st = m['state'];
  if (s is! String ||
      s.isEmpty ||
      !isUuid4(i) ||
      !isHex64(id) ||
      !isSourceId(src) ||
      st is! String ||
      !finals.contains(st) ||
      m['event_id'] != '' ||
      m['kind'] != 'finalNonDelivery' ||
      m['reference'] != 'source:$id') {
    return false;
  }
  if (v3SourceIdentity(sourceId: src as String, state: st) != id) return false;
  return '${v3Hash(s)}:$i' == keySuffix;
}

/// 한 K에 대한 reference 감사 입력. rows는 S의 관련 prefix **전체**를 읽은 값이다.
class ReferenceAudit {
  ReferenceAudit(this.verdict, this.reason);
  final RefVerdict verdict;
  final String reason;
  bool get clear => verdict.clear;
}

/// §4.3~§4.4 + §5: S의 intent_item/settlement/qintent/qguard/repair 전체를 읽어 K에 대해 판정한다.
/// [tracking]은 delivered 정착의 자기 event 근거 확인용 (tracking:K 본문).
Future<ReferenceAudit> auditReferences(
  DatabaseExecutor tx,
  QuarantineTarget t,
  String local,
) async {
  final q = queueScopeOf(t.account, t.dataset, local);
  final k = t.eventId;
  final rows = await tx.rawQuery(
    "SELECT key, value FROM $gcStateTable WHERE scope=? AND ("
    "substr(key,1,12)='intent_item:' OR substr(key,1,11)='settlement:' OR "
    "substr(key,1,8)='qintent:' OR substr(key,1,7)='qguard:' OR substr(key,1,7)='repair:')",
    [t.stateScope],
  );
  final links = <String, Map<String, Object?>>{}; // suffix → raw
  final setts = <String, Map<String, Object?>>{};
  final intents = <String, Map<String, Object?>>{};
  final guards = <String, Map<String, Object?>>{};
  Map<String, Object?>? repair;
  var repairKeyed = false;
  for (final r in rows) {
    final key = r['key'] as String;
    final raw = r['value'];
    if (key == 'repair:$k') repairKeyed = true;
    final m = raw is String ? _obj(raw) : null;
    if (m == null) {
      // 손상 JSON: K와 무관함을 증명할 수 없다(R1). 해당 S 보존.
      return ReferenceAudit(RefVerdict.unknown, 'corrupt_row:$key');
    }
    if (key.startsWith('intent_item:')) {
      links[key.substring(12)] = m;
    } else if (key.startsWith('settlement:')) {
      setts[key.substring(11)] = m;
    } else if (key.startsWith('qintent:')) {
      intents[key] = m;
    } else if (key.startsWith('qguard:')) {
      guards[key] = m;
    } else if (key.startsWith('repair:')) {
      final id = m['event_id'];
      if (!isUuid4(id) ||
          key != 'repair:$id' ||
          m['requested'] is! bool ||
          !isSourceId(m['source_report_id']) ||
          !isHex64(m['raw_sha256']) ||
          !isHex64(m['supplement_sha256']) ||
          !isUuid(m['connection_id']) ||
          !isUuid(m['consent_grant_id']) ||
          !isPosInt(m['writer_epoch'])) {
        return ReferenceAudit(
          RefVerdict.unknown,
          'repair_type_or_address:$key',
        );
      }
      if (id == k) repair = m;
    }
  }

  // --- intent_item/settlement (R0..R9) ---
  var sawRef = false, sawUnrelated = false;
  final linkSuffixes = <String>{};
  for (final e in links.entries) {
    final suffix = e.key;
    final lm = e.value;
    final L = _decodeLink(lm);
    if (L == null) {
      // 필수 필드 누락/타입 오류: K를 가리키는지 알 수 없다 → unknown (R1)
      return ReferenceAudit(RefVerdict.unknown, 'link_malformed:$suffix');
    }
    if ('${v3Hash(L.scope)}:${L.itemId}' != suffix || L.scope != q) {
      return ReferenceAudit(RefVerdict.unknown, 'link_address:$suffix');
    }
    if ((await tx.rawQuery(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='v3_source_queue'",
    )).isNotEmpty) {
      final queue = await tx.query(
        'v3_source_queue',
        where: 'item_id=?',
        whereArgs: [L.itemId],
      );
      if (queue.isNotEmpty &&
          (queue.length != 1 ||
              queue.single['scope'] != L.scope ||
              !isUuid4(queue.single['item_id']) ||
              queue.single['source_id'] != L.sourceId ||
              !isSourceId(queue.single['source_id']) ||
              queue.single['identity'] != L.identity ||
              !isHex64(queue.single['identity']) ||
              queue.single['source_state'] != L.state)) {
        return ReferenceAudit(RefVerdict.unresolved, 'queue_mismatch:$suffix');
      }
    }
    linkSuffixes.add(suffix);
    if (L.eventId != k) {
      sawUnrelated = true;
      continue;
    } // 다른 event만 가리킴 → 무관(R8)
    sawRef = true;
    // L의 주소·scope·내용을 K와 순수 재계산으로 대조
    if ('${v3Hash(L.scope)}:${L.itemId}' != suffix ||
        L.scope != q ||
        L.sourceId != t.sourceReportId ||
        L.revision != t.sourceRevision ||
        L.identity != t.identity) {
      return ReferenceAudit(RefVerdict.unresolved, 'link_mismatch:$suffix');
    }
    final sm = setts[suffix];
    if (sm == null) {
      return ReferenceAudit(
        RefVerdict.unresolved,
        'no_settlement:$suffix',
      ); // R3
    }
    final E = _decodeSettlement(sm);
    if (E == null) {
      return ReferenceAudit(
        RefVerdict.unresolved,
        'settlement_malformed:$suffix',
      ); // R4
    }
    if ('${v3Hash(E.scope)}:${E.itemId}' != suffix ||
        E.eventId != k ||
        E.eventId != L.eventId ||
        E.scope != L.scope ||
        E.itemId != L.itemId ||
        E.sourceId != L.sourceId ||
        E.identity != L.identity ||
        E.state != L.state) {
      return ReferenceAudit(
        RefVerdict.unresolved,
        'settlement_mismatch:$suffix',
      ); // R4
    }
    // R5: kind/reference가 자기 event의 적법한 내구 정착인가
    switch (E.kind) {
      case 'delivered':
        if (E.reference != 'tracking:$k') {
          return ReferenceAudit(RefVerdict.unresolved, 'delivered_ref:$suffix');
        }
        final tr = await tx.query(
          gcStateTable,
          columns: ['value'],
          where: 'scope=? AND key=?',
          whereArgs: [t.stateScope, 'tracking:$k'],
        );
        final tm = tr.isEmpty ? null : _obj(tr.single['value'] as String);
        if (tm == null || validGcTracking(tm, t, k) == null) {
          return ReferenceAudit(
            RefVerdict.unresolved,
            'delivered_no_tracking:$suffix',
          );
        }
      case 'quarantinedDurable':
        if (E.reference != 'quarantined:$k') {
          return ReferenceAudit(
            RefVerdict.unresolved,
            'quarantined_ref:$suffix',
          );
        }
      default:
        // finalNonDelivery(event-bound) 및 알 수 없는 kind: K 자신의 정착이 아니다.
        return ReferenceAudit(
          RefVerdict.unresolved,
          'kind_not_event_settlement:$suffix',
        );
    }
  }
  // settlement 중 L 없이 K를 가리키는 것 (R7), 형식 불명 (R1)
  for (final e in setts.entries) {
    final suffix = e.key;
    final sm = e.value;
    if (_isSourceFinal(sm, suffix)) {
      sawUnrelated = true;
      if (sm['scope'] != q) {
        return ReferenceAudit(RefVerdict.unknown, 'source_final_scope:$suffix');
      }
      continue;
    }
    final E = _decodeSettlement(sm);
    if (E == null) {
      return ReferenceAudit(
        RefVerdict.unknown,
        'settlement_unclassifiable:$suffix',
      );
    }
    if ('${v3Hash(E.scope)}:${E.itemId}' != suffix || E.scope != q) {
      return ReferenceAudit(RefVerdict.unknown, 'settlement_address:$suffix');
    }
    if (E.eventId == k && !linkSuffixes.contains(suffix)) {
      return ReferenceAudit(
        RefVerdict.unknown,
        'settlement_without_link:$suffix',
      ); // R7
    }
    if ((E.kind == 'delivered' && E.reference != 'tracking:${E.eventId}') ||
        (E.kind == 'quarantinedDurable' &&
            E.reference != 'quarantined:${E.eventId}') ||
        E.kind == 'finalNonDelivery') {
      return ReferenceAudit(
        RefVerdict.unknown,
        'settlement_reference_unknown:$suffix',
      );
    }
    if (E.eventId != k) sawUnrelated = true;
    final l = links[suffix];
    if (E.eventId == k && l != null && _decodeLink(l)?.eventId != k) {
      return ReferenceAudit(
        RefVerdict.unknown,
        'settlement_link_other_event:$suffix',
      ); // R7
    }
  }

  // --- qintent / qguard / repair (§5) ---
  final repairOk =
      repair != null &&
      repair['event_id'] == k &&
      repair['requested'] == true &&
      isSourceId(repair['source_report_id']) &&
      repair['source_report_id'] == t.sourceReportId &&
      repair['raw_sha256'] == t.rawSha256 &&
      repair['supplement_sha256'] == t.supplementSha256 &&
      repair['connection_id'] == t.connectionId &&
      repair['consent_grant_id'] == t.consentGrantId &&
      isPosInt(repair['writer_epoch']) &&
      repair['writer_epoch'] == t.writerEpoch;
  for (final e in intents.entries) {
    final m = e.value;
    final id = m['quarantined_event_id'];
    final keyEvent = e.key.substring(e.key.lastIndexOf(':') + 1);
    if (id is! String || id.isEmpty) {
      return ReferenceAudit(RefVerdict.unknown, 'qintent_no_event:${e.key}');
    }
    if (keyEvent != id) {
      return ReferenceAudit(
        RefVerdict.unknown,
        'qintent_key_event_mismatch:${e.key}',
      );
    }
    final src = m['source_report_id'],
        raw = m['raw_sha256'],
        supp = m['supplement_sha256'];
    if (!isUuid4(id) ||
        !isSourceId(src) ||
        !isHex64(raw) ||
        !isHex64(supp) ||
        !isUuid(m['connection_id']) ||
        !isUuid(m['consent_grant_id']) ||
        !isPosInt(m['writer_epoch'])) {
      return ReferenceAudit(RefVerdict.unknown, 'qintent_type:${e.key}');
    }
    final hash = quarantineGuardKey(
      sourceReportId: src as String,
      rawSha256: raw,
      supplementSha256: supp,
      connectionId: m['connection_id'],
      consentGrantId: m['consent_grant_id'],
      writerEpoch: m['writer_epoch'],
    ).substring(7);
    if (e.key != 'qintent:$hash:$id') {
      return ReferenceAudit(RefVerdict.unknown, 'qintent_address:${e.key}');
    }
    if (id != k) {
      sawUnrelated = true;
      continue;
    }
    if (src != t.sourceReportId ||
        raw != t.rawSha256 ||
        supp != t.supplementSha256 ||
        m['connection_id'] != t.connectionId ||
        m['consent_grant_id'] != t.consentGrantId ||
        m['writer_epoch'] != t.writerEpoch) {
      return ReferenceAudit(RefVerdict.unresolved, 'qintent_target');
    }
    sawRef = true;
    // 이 K의 qintent는 repair가 정확히 일치할 때만 해제(intent_item 해제와 무관).
    if (!repairOk) {
      return ReferenceAudit(
        RefVerdict.unresolved,
        'qintent_no_repair:${e.key}',
      );
    }
  }
  for (final e in guards.entries) {
    final m = e.value, rep = e.value['quarantined_event_id'];
    if (m['guard_version'] is! int ||
        m['guard_version'] != 2 ||
        !isUuid4(rep) ||
        !isSourceId(m['source_report_id']) ||
        !isHex64(m['raw_sha256']) ||
        !isHex64(m['supplement_sha256']) ||
        !isUuid(m['connection_id']) ||
        !isUuid(m['consent_grant_id']) ||
        !isPosInt(m['writer_epoch']) ||
        !isPosInt(m['intent_count'])) {
      return ReferenceAudit(RefVerdict.unknown, 'qguard_type:${e.key}');
    }
    final expected = quarantineGuardKey(
      sourceReportId: m['source_report_id'] as String,
      rawSha256: m['raw_sha256'],
      supplementSha256: m['supplement_sha256'],
      connectionId: m['connection_id'],
      consentGrantId: m['consent_grant_id'],
      writerEpoch: m['writer_epoch'],
    );
    final prefix = 'qintent:${expected.substring(7)}:';
    final group = intents.entries
        .where((i) => i.key.startsWith(prefix))
        .toList();
    if (e.key != expected ||
        m['intent_prefix'] != prefix ||
        group.length != m['intent_count'] ||
        !group.any((i) => i.value['quarantined_event_id'] == rep)) {
      return ReferenceAudit(RefVerdict.unknown, 'qguard_set:${e.key}');
    }
  }
  if (repairKeyed && repair == null) {
    return ReferenceAudit(RefVerdict.unknown, 'repair_malformed');
  }
  return ReferenceAudit(
    sawRef
        ? RefVerdict.released
        : sawUnrelated
        ? RefVerdict.notRelevant
        : RefVerdict.noReference,
    'ok',
  );
}

bool isGcMs(Object? v) => isIntIn(v, 0, 8640000000000000);
Future<GcDecoded<Map<String, Object?>>> readGcRecord(
  DatabaseExecutor tx,
  String run,
  int attempt,
  String key,
) async {
  final rows = await tx.query(
    'campaign_reconcile_rec',
    columns: ['value_json'],
    where: 'run_key=? AND attempt_seq=? AND rec_key=?',
    whereArgs: [run, attempt, key],
  );
  return decodeGcObject(
    rows.isEmpty ? null : rows.single['value_json'] as String,
  );
}

bool validGcTuple(Object? value) {
  final m = gcObject(value);
  if (m == null) return false;
  const fields = {
    'state_scope',
    'owner',
    'dataset',
    'local',
    'connection_id',
    'consent_grant_id',
    'writer_epoch',
    'source_report_key',
    'content_revision',
    'raw_sha256',
    'supplement_sha256',
  };
  return m.keys.toSet().containsAll(fields) &&
      m.length == fields.length &&
      isHex64(m['state_scope']) &&
      isUuid(m['owner']) &&
      isHex64(m['dataset']) &&
      isUuid(m['local']) &&
      isUuid(m['connection_id']) &&
      isUuid(m['consent_grant_id']) &&
      isPosInt(m['writer_epoch']) &&
      isHex64(m['source_report_key']) &&
      isPosInt(m['content_revision']) &&
      isHex64(m['raw_sha256']) &&
      isHex64(m['supplement_sha256']);
}

bool validGcProofRef(Object? value, String type) {
  final m = gcObject(value);
  if (m == null) return false;
  if (type == 'GR-C') {
    const fields = {
      'run_key',
      'attempt_seq',
      'request_id',
      'certificate_id',
      'cert_digest',
      'copy_digest',
      'manifest_version',
      'manifest_sha256',
      'target_sha256',
      'local',
    };
    return m.length == fields.length &&
        m.keys.toSet().containsAll(fields) &&
        isHex64(m['run_key']) &&
        isPosInt(m['attempt_seq']) &&
        isUuid(m['request_id']) &&
        isUuid(m['certificate_id']) &&
        isHex64(m['cert_digest']) &&
        isHex64(m['copy_digest']) &&
        isUuid(m['manifest_version']) &&
        isHex64(m['manifest_sha256']) &&
        isHex64(m['target_sha256']) &&
        isUuid(m['local']);
  }
  if (type == 'GR-N') {
    const fields = {
      'e2_event_id',
      'request_id',
      'request_digest',
      'ack_digest',
      'receipt_id',
      'receipt_content_digest',
      'binding_digest',
      'tracking_digest',
    };
    return m.length == fields.length &&
        m.keys.toSet().containsAll(fields) &&
        isUuid4(m['e2_event_id']) &&
        isUuid(m['request_id']) &&
        isUuid(m['receipt_id']) &&
        [
          'request_digest',
          'ack_digest',
          'receipt_content_digest',
          'binding_digest',
          'tracking_digest',
        ].every((f) => isHex64(m[f]));
  }
  return false;
}
