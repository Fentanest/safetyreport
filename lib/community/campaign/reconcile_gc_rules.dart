// M1d GC 적격 판정 정본 (Astra `reports/m1d-gc-rule-astra.md` §2~§5, §8)의 순수 판정기.
//
// 원칙: 비교 전에 **필드 존재와 타입**을 먼저 확정한다. `null==null`, 빈 문자열끼리 일치,
// 숫자 변환, 기본값 보충으로 증거를 만들지 않는다. 판정 불가(unknown)는 false가 아니라
// **미해결 보존**이다. 이 파일은 DB를 읽기만 하고 아무것도 쓰지 않는다.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqflite/sqflite.dart';

import '../v3/source_queue.dart' show v3SourceIdentity;
import '../v3/wire.dart' show v3Hash, v3SourceKey;
import 'campaign_codec.dart' show campaignCanonicalDigest;

const gcStateTable = 'v3_client_state';
const int _maxSafeInt = 9007199254740991;

final _hex64Re = RegExp(r'^[0-9a-f]{64}$');
final _uuidRe = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
final _uuid4Re = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');
final _sourceIdRe = RegExp(r'^[0-9A-Za-z_-]{1,40}$');
final _utcRe = RegExp(r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(\.\d{1,6})?Z$');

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
      supplementSha256: supplementSha256);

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
  if (!isUuid4(eventId)) return null;
  final Object? qb;
  final Object? marker;
  try {
    qb = jsonDecode(qbatchRaw);
    marker = markerRaw == null ? null : jsonDecode(markerRaw);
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
  if (events is! List || events.length != 1 || events.single is! Map) return null;
  final e = events.single as Map;
  final sid = e['source_report_id'], rev = e['source_revision'];
  if (e['event_id'] != eventId ||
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
  if (bytes.length != size || sha256.convert(bytes).toString() != rawSha) return null;
  final supp = e['supplement'];
  final suppSha = e['supplement_sha256'];
  if (supp is! Map || !isHex64(suppSha) || v3Hash(supp) != suppSha) return null;
  // marker는 qbatch/event와 정확히 일치(빈 값·불명 binding은 보존).
  if (marker['source_report_id'] != sid ||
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

enum RefVerdict { noReference, released, notRelevant, unresolved, unknown, scanIncomplete }

extension RefVerdictX on RefVerdict {
  bool get clear =>
      this == RefVerdict.noReference ||
      this == RefVerdict.released ||
      this == RefVerdict.notRelevant;
}

Map<String, Object?>? _obj(String raw) {
  try {
    final v = jsonDecode(raw);
    return v is Map ? v.cast<String, Object?>() : null;
  } on FormatException {
    return null;
  }
}

/// 디코드 결과: 필수 필드·타입을 통과한 값만 담는다. 하나라도 어긋나면 null.
class _Link {
  _Link(this.scope, this.itemId, this.identity, this.sourceId, this.state,
      this.eventId, this.revision);
  final String scope, itemId, identity, sourceId, state, eventId;
  final int revision;
}

_Link? _decodeLink(Map<String, Object?> m) {
  final s = m['scope'], i = m['item_id'], id = m['identity'], src = m['source_id'];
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
  return _Link(s, i as String, id as String, src as String, st as String, ev as String, rev as int);
}

class _Settle {
  _Settle(this.scope, this.itemId, this.identity, this.sourceId, this.state,
      this.eventId, this.kind, this.reference);
  final String scope, itemId, identity, sourceId, state, eventId, kind, reference;
}

/// 자기 event 정착(ready) 형식. `event_id=''` source-final variant는 별도 [_isSourceFinal].
_Settle? _decodeSettlement(Map<String, Object?> m) {
  final s = m['scope'], i = m['item_id'], id = m['identity'], src = m['source_id'];
  final st = m['state'], ev = m['event_id'], kind = m['kind'], ref = m['reference'];
  if (s is! String ||
      s.isEmpty ||
      !isUuid4(i) ||
      !isHex64(id) ||
      !isSourceId(src) ||
      st != 'ready' ||
      !isUuid4(ev) ||
      kind is! String ||
      ref is! String ||
      ref.isEmpty) {
    return null;
  }
  return _Settle(s, i as String, id as String, src as String, st as String,
      ev as String, kind, ref);
}

/// 완전한 source-final variant인가(= K와 무관한 정상 non-ready 큐 기록).
bool _isSourceFinal(Map<String, Object?> m, String keySuffix) {
  final s = m['scope'], i = m['item_id'], id = m['identity'], src = m['source_id'];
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
    } else if (key == 'repair:$k') {
      repair = m;
    }
  }

  // --- intent_item/settlement (R0..R9) ---
  var sawRef = false;
  final linkSuffixes = <String>{};
  for (final e in links.entries) {
    final suffix = e.key;
    final lm = e.value;
    final L = _decodeLink(lm);
    if (L == null) {
      // 필수 필드 누락/타입 오류: K를 가리키는지 알 수 없다 → unknown (R1)
      return ReferenceAudit(RefVerdict.unknown, 'link_malformed:$suffix');
    }
    linkSuffixes.add(suffix);
    if (L.eventId != k) continue; // 다른 event만 가리킴 → 무관(R8)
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
    if (sm == null) return ReferenceAudit(RefVerdict.unresolved, 'no_settlement:$suffix'); // R3
    final E = _decodeSettlement(sm);
    if (E == null) return ReferenceAudit(RefVerdict.unresolved, 'settlement_malformed:$suffix'); // R4
    if ('${v3Hash(E.scope)}:${E.itemId}' != suffix ||
        E.eventId != k ||
        E.eventId != L.eventId ||
        E.scope != L.scope ||
        E.itemId != L.itemId ||
        E.sourceId != L.sourceId ||
        E.identity != L.identity ||
        E.state != L.state) {
      return ReferenceAudit(RefVerdict.unresolved, 'settlement_mismatch:$suffix'); // R4
    }
    // R5: kind/reference가 자기 event의 적법한 내구 정착인가
    switch (E.kind) {
      case 'delivered':
        if (E.reference != 'tracking:$k') {
          return ReferenceAudit(RefVerdict.unresolved, 'delivered_ref:$suffix');
        }
        final tr = await tx.query(gcStateTable,
            columns: ['value'],
            where: 'scope=? AND key=?',
            whereArgs: [t.stateScope, 'tracking:$k']);
        final tm = tr.isEmpty ? null : _obj(tr.single['value'] as String);
        final ev = tm?['event'];
        if (ev is! Map ||
            ev['event_id'] != k ||
            ev['source_report_id'] != t.sourceReportId ||
            ev['source_revision'] != t.sourceRevision) {
          return ReferenceAudit(RefVerdict.unresolved, 'delivered_no_tracking:$suffix');
        }
      case 'quarantinedDurable':
        if (E.reference != 'quarantined:$k') {
          return ReferenceAudit(RefVerdict.unresolved, 'quarantined_ref:$suffix');
        }
      default:
        // finalNonDelivery(event-bound) 및 알 수 없는 kind: K 자신의 정착이 아니다.
        return ReferenceAudit(RefVerdict.unresolved, 'kind_not_event_settlement:$suffix');
    }
  }
  // settlement 중 L 없이 K를 가리키는 것 (R7), 형식 불명 (R1)
  for (final e in setts.entries) {
    final suffix = e.key;
    final sm = e.value;
    if (_isSourceFinal(sm, suffix)) {
      // KnownNonEvent. 같은 주소에 K를 가리키는 L이 있으면 위에서 이미 R5로 걸렸다.
      continue;
    }
    final E = _decodeSettlement(sm);
    if (E == null) return ReferenceAudit(RefVerdict.unknown, 'settlement_unclassifiable:$suffix');
    if (E.eventId == k && !linkSuffixes.contains(suffix)) {
      return ReferenceAudit(RefVerdict.unknown, 'settlement_without_link:$suffix'); // R7
    }
    final l = links[suffix];
    if (E.eventId == k && l != null && _decodeLink(l)?.eventId != k) {
      return ReferenceAudit(RefVerdict.unknown, 'settlement_link_other_event:$suffix'); // R7
    }
  }

  // --- qintent / qguard / repair (§5) ---
  final repairOk = repair != null &&
      repair['event_id'] == k &&
      repair['requested'] == true &&
      (repair['source_report_id'] == null || repair['source_report_id'] == t.sourceReportId) &&
      repair['raw_sha256'] == t.rawSha256 &&
      repair['supplement_sha256'] == t.supplementSha256 &&
      repair['connection_id'] == t.connectionId &&
      repair['consent_grant_id'] == t.consentGrantId &&
      repair['writer_epoch'] == t.writerEpoch;
  for (final e in intents.entries) {
    final m = e.value;
    final id = m['quarantined_event_id'];
    final keyEvent = e.key.substring(e.key.lastIndexOf(':') + 1);
    if (id is! String || id.isEmpty) {
      return ReferenceAudit(RefVerdict.unknown, 'qintent_no_event:${e.key}');
    }
    if (keyEvent != id) {
      return ReferenceAudit(RefVerdict.unknown, 'qintent_key_event_mismatch:${e.key}');
    }
    if (id != k) continue;
    sawRef = true;
    // 이 K의 qintent는 repair가 정확히 일치할 때만 해제(intent_item 해제와 무관).
    if (!repairOk) return ReferenceAudit(RefVerdict.unresolved, 'qintent_no_repair:${e.key}');
  }
  for (final e in guards.entries) {
    final m = e.value;
    // qguard 요약은 표시용. legacy(요약 version 없음)이거나 대표가 K인데 qintent 집합에
    // K가 없으면 대표 하나만 보고 판단하지 않고 보존한다.
    final rep = m['quarantined_event_id'];
    if (rep is! String) return ReferenceAudit(RefVerdict.unknown, 'qguard_legacy:${e.key}');
    if (rep == k) {
      final hasIntent = intents.values.any((i) => i['quarantined_event_id'] == k);
      if (!hasIntent && !repairOk) {
        return ReferenceAudit(RefVerdict.unknown, 'qguard_without_qintent:${e.key}');
      }
    }
  }
  if (repairKeyed && repair == null) {
    return ReferenceAudit(RefVerdict.unknown, 'repair_malformed');
  }
  return ReferenceAudit(sawRef ? RefVerdict.released : RefVerdict.noReference, 'ok');
}
