// Fixed contract projection used only by the GC verifier; generated from the
// adjacent contracts. The consistency test compares these to the source schemas.
library;

import 'dart:convert';
import 'reconcile_gc_rules.dart' show parseStrictUtc, isUuid;

final Map<String, Object?> gcWireSchemas =
    _freeze(
          jsonDecode(
            r'''{"receipt-query-response.schema.json":{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://safemap.worklazy.net/contracts/community-ingest-v3/receipt-query-response.schema.json","type":"object","additionalProperties":true,"properties":{"protocol":{"const":3},"results":{"type":"array","items":{"type":"object","additionalProperties":true,"properties":{"event_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"state":{"enum":["unknown","received","parse_pending","parse_failed","quarantined","published","hidden","not_public","superseded","rejected","stale_ignored"]},"receipt_id":{"anyOf":[{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},{"type":"null"}]},"content":{"anyOf":[{"$ref":"content-key.schema.json"},{"type":"null"}]},"attested":{"type":"boolean"},"not_public_reason":{"anyOf":[{"type":"string","minLength":1,"maxLength":80},{"type":"null"}],"description":"Generic policy/quality reason only; no per-report ownership_review signal."}},"required":["event_id","state","receipt_id","content","attested","not_public_reason"]},"minItems":1,"maxItems":20},"ownership_block_version":{"const":1},"account_upload":{"$ref":"account-upload.schema.json"}},"required":["protocol","results"]},"content-key.schema.json":{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://safemap.worklazy.net/contracts/community-ingest-v3/content-key.schema.json","type":"object","additionalProperties":true,"properties":{"source_report_key":{"type":"string","pattern":"^[0-9a-f]{64}$"},"raw_sha256":{"anyOf":[{"type":"string","pattern":"^[0-9a-f]{64}$"},{"type":"null"}]},"supplement_sha256":{"anyOf":[{"type":"string","pattern":"^[0-9a-f]{64}$"},{"type":"null"}]},"content_revision":{"type":"integer","minimum":1,"maximum":9007199254740991}},"required":["source_report_key","raw_sha256","supplement_sha256","content_revision"]},"ack.schema.json":{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://safemap.worklazy.net/contracts/community-ingest-v3/ack.schema.json","type":"object","additionalProperties":true,"properties":{"protocol":{"const":3},"request_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"request_digest":{"type":"string","pattern":"^[0-9a-f]{64}$"},"results":{"type":"array","items":{"type":"object","additionalProperties":true,"properties":{"event_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"status":{"enum":["stored","attestation_promoted","duplicate","stale_ignored","superseded","quarantined","rejected"]},"durable":{"type":"boolean"},"receipt_id":{"anyOf":[{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},{"type":"null"}]},"content":{"anyOf":[{"$ref":"content-key.schema.json"},{"type":"null"}]},"attested":{"type":"boolean"},"parse_status":{"enum":["pending","reused","succeeded","failed","dead","not_applicable"]},"publication_status":{"enum":["pending","published","hidden","not_public","quarantined"]},"not_public_reason":{"anyOf":[{"type":"string","minLength":1,"maxLength":80},{"type":"null"}]},"error":{"type":"object","additionalProperties":false,"properties":{"code":{"const":"ownership_excluded"},"retryable":{"const":false}},"required":["code","retryable"]}},"required":["event_id","status","durable","receipt_id","content","attested","parse_status","publication_status","not_public_reason"]},"minItems":1,"maxItems":20},"challenge":{"anyOf":[{"$ref":"challenge.schema.json"},{"type":"null"}]},"dataset_revision":{"type":"string","minLength":1,"maxLength":80},"eligibility_revision":{"type":"string","minLength":1,"maxLength":80}},"required":["protocol","request_id","request_digest","results","challenge","dataset_revision","eligibility_revision"]},"challenge.schema.json":{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://safemap.worklazy.net/contracts/community-ingest-v3/challenge.schema.json","type":"object","additionalProperties":true,"properties":{"id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"account_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"dataset_key":{"type":"string","pattern":"^[0-9a-f]{64}$"},"connection_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"key_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"targets":{"type":"array","items":{"type":"object","additionalProperties":true,"properties":{"source_report_key":{"type":"string","pattern":"^[0-9a-f]{64}$"},"baseline_revision":{"type":"integer","minimum":1,"maximum":9007199254740991}},"required":["source_report_key","baseline_revision"]},"minItems":1,"maxItems":3},"comparator_version":{"type":"string","minLength":1,"maxLength":80},"issued_at":{"type":"string","format":"date-time","pattern":"^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(\\.\\d{1,6})?Z$"},"expires_at":{"type":"string","format":"date-time","pattern":"^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(\\.\\d{1,6})?Z$"},"nonce":{"type":"string","minLength":1,"maxLength":128},"policy_epoch":{"type":"integer","minimum":1,"maximum":9007199254740991},"mode":{"enum":["observe","enforce"]},"score_generation":{"type":"integer","minimum":1,"maximum":9007199254740991}},"required":["id","account_id","dataset_key","connection_id","key_id","targets","comparator_version","issued_at","expires_at","nonce","policy_epoch","mode","score_generation"]},"reconcile-request.schema.json":{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://safemap.worklazy.net/contracts/community-ingest-v3/reconcile-request.schema.json","type":"object","additionalProperties":false,"properties":{"protocol":{"const":3},"contract":{"const":"community-ingest-v3"},"request_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"purpose":{"enum":["campaign","recovery"]},"session_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"key_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"account_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"dataset_key":{"type":"string","pattern":"^[0-9a-f]{64}$"},"connection_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"consent_grant_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"consent_epoch":{"type":"integer","minimum":1,"maximum":9007199254740991},"writer_epoch":{"type":"integer","minimum":1,"maximum":9007199254740991},"sequence":{"type":"integer","minimum":1,"maximum":9007199254740991},"signature":{"type":"string","pattern":"^[A-Za-z0-9_-]{86}$"},"campaign_generation":{"type":"integer","minimum":1,"maximum":9007199254740991},"manifest_version":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"run_id":{"type":"string","format":"uuid","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"total_pages":{"type":"integer","minimum":1,"maximum":100000},"total_items":{"type":"integer","minimum":0,"maximum":9007199254740991},"manifest_sha256":{"type":"string","pattern":"^[0-9a-f]{64}$"},"cursor":{"anyOf":[{"type":"string","minLength":1,"maxLength":200,"pattern":"^[0-9a-f]{64}$"},{"type":"null"}]},"account_control_revision":{"type":"string","pattern":"^(0|[1-9][0-9]{0,18})$","description":"Current own account_upload.revision, applied from a complete own ownership-status snapshot. Compared for exact equality in the final write transaction. Signed as part of the body where the route is signed."}},"required":["protocol","contract","request_id","purpose","session_id","key_id","account_id","dataset_key","connection_id","consent_grant_id","consent_epoch","writer_epoch","sequence","signature","campaign_generation","manifest_version","run_id","total_pages","total_items","manifest_sha256","cursor","account_control_revision"]},"observation.schema.json":{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://safemap.worklazy.net/contracts/community-ingest-v3/observation.schema.json","title":"observation-v5 공유 payload","type":"object","additionalProperties":false,"required":["address","agency_name","amount","category","completed_date","disposition","location","manager_name","report_date","status","status_raw","vehicle_raw","violation_law","source_agency_code","rating"],"properties":{"address":{"type":["string","null"],"minLength":1,"maxLength":200},"agency_name":{"type":["string","null"],"minLength":1,"maxLength":200},"manager_name":{"type":["string","null"],"minLength":1,"maxLength":160},"vehicle_raw":{"type":["string","null"],"minLength":1,"maxLength":64},"status_raw":{"type":["string","null"],"minLength":1,"maxLength":40},"amount":{"type":"object","additionalProperties":false,"required":["confirmed_won","kind","penalty_points"],"properties":{"confirmed_won":{"type":["integer","null"],"minimum":0,"maximum":100000000},"kind":{"enum":["fine","penalty","combined","unknown"]},"penalty_points":{"type":["integer","null"],"minimum":0,"maximum":1000}}},"category":{"enum":["traffic","parking","safety","living","other"]},"completed_date":{"type":["string","null"],"pattern":"^\\d{4}-\\d{2}-\\d{2}$"},"report_date":{"type":["string","null"],"pattern":"^\\d{4}-\\d{2}-\\d{2}$"},"disposition":{"enum":["fine","warning","penalty","none","unknown"]},"status":{"enum":["accepted","partial","rejected","completed_unknown","withdrawn","transferred","processing","supplement","other"]},"location":{"type":"object","additionalProperties":false,"required":["lat","lng","source"],"properties":{"lat":{"type":["string","null"],"pattern":"^-?\\d{1,3}\\.\\d{1,17}$"},"lng":{"type":["string","null"],"pattern":"^-?\\d{1,3}\\.\\d{1,17}$"},"source":{"enum":["geocode","none"]}}},"violation_law":{"type":["string","null"],"minLength":1,"maxLength":60},"source_agency_code":{"type":["string","null"],"minLength":1,"maxLength":32},"rating":{"type":["integer","null"],"minimum":1,"maximum":5},"fine_estimate":{"type":"object","additionalProperties":false,"required":["won","rule","rule_version"],"properties":{"won":{"type":"integer","minimum":1,"maximum":100000000},"rule":{"enum":["bus_lane","parking","hydrant","school_zone","ev_charging","disabled_parking","fire_lane","waste","overnight_truck"]},"rule_version":{"type":"string","minLength":1,"maxLength":40}}}}},"supplement.schema.json":{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://safemap.worklazy.net/contracts/community-ingest-v3/supplement.schema.json","type":"object","additionalProperties":false,"properties":{"rating":{"type":["integer","null"],"minimum":1,"maximum":5},"rating_cause":{"type":["string","null"],"minLength":1,"maxLength":10000},"survey_state":{"type":["string","null"],"minLength":1,"maxLength":80},"photo_first_at":{"type":["string","null"],"minLength":1,"maxLength":80},"photo_last_at":{"type":["string","null"],"minLength":1,"maxLength":80},"photo_count":{"type":["integer","null"],"minimum":0,"maximum":1000000},"list":{"type":"object","additionalProperties":false,"properties":{"title":{"type":["string","null"],"minLength":1,"maxLength":1000},"report_date":{"type":["string","null"],"minLength":1,"maxLength":80},"status":{"type":["string","null"],"minLength":1,"maxLength":80},"entry_value":{"type":["string","null"],"minLength":1,"maxLength":200},"ssnpc_cd":{"type":["string","null"],"minLength":1,"maxLength":32},"ssnpc_type":{"type":["string","null"],"minLength":1,"maxLength":32}},"required":["title","report_date","status","entry_value","ssnpc_cd","ssnpc_type"]}},"required":["rating","rating_cause","survey_state","photo_first_at","photo_last_at","photo_count","list"]},"event.schema.json":{"$schema":"https://json-schema.org/draft/2020-12/schema","$id":"https://safemap.worklazy.net/contracts/community-ingest-v3/event.schema.json","type":"object","additionalProperties":false,"required":["event_id","event_type","source_system","source_report_id","source_revision","writer_epoch","captured_at","raw","supplement","supplement_sha256","metadata"],"properties":{"event_id":{"type":"string","pattern":"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"},"event_type":{"enum":["completed_observation","location_supplement","reshare"]},"source_system":{"const":"safetyreport"},"source_report_id":{"type":"string","pattern":"^[0-9A-Za-z_-]{1,40}$"},"report_number":{"type":["string","null"],"pattern":"^SPP-(?:[0-9]{4,6}-[0-9]{6,8}|[0-9]{4}-[0-9]{2}[A-Z][0-9]{4})$"},"source_revision":{"type":"integer","minimum":1,"maximum":9007199254740991},"writer_epoch":{"type":"integer","minimum":1,"maximum":9007199254740991},"captured_at":{"type":"string","pattern":"^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(\\.\\d{1,6})?Z$"},"raw":{"type":"object","additionalProperties":false,"properties":{"body":{"type":"string","minLength":1,"maxLength":1048576,"description":"JSON 객체 텍스트(result 는 객체). 어느 객체에서든 중복 키, 짝 없는 UTF-16 surrogate(문자·이스케이프), U+0000 이 있으면 422 raw_invalid."},"sha256":{"type":"string","pattern":"^[0-9a-f]{64}$"},"size":{"type":"integer","minimum":1,"maximum":1048576},"fetched_at":{"type":"string","format":"date-time","pattern":"^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(\\.\\d{1,6})?Z$"},"source":{"type":"string","minLength":1,"maxLength":80}},"required":["body","sha256","size","fetched_at","source"]},"supplement":{"$ref":"supplement.schema.json"},"supplement_sha256":{"type":"string","pattern":"^[0-9a-f]{64}$"},"client_observation":{"$ref":"observation.schema.json"},"client_observation_sha256":{"type":"string","pattern":"^[0-9a-f]{64}$"},"metadata":{"type":"object","additionalProperties":false,"properties":{"collection_purpose":{"enum":["sync","stored_backfill","campaign","recovery","challenge"]},"freshly_fetched":{"type":"boolean"},"original_client_version":{"anyOf":[{"type":"string","minLength":1,"maxLength":40},{"type":"null"}]},"collected_at":{"anyOf":[{"type":"string","format":"date-time","pattern":"^\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}(\\.\\d{1,6})?Z$"},{"type":"null"}]}},"required":["collection_purpose","freshly_fetched","original_client_version","collected_at"]}},"dependentRequired":{"client_observation":["client_observation_sha256"],"client_observation_sha256":["client_observation"]}}}''',
          ),
        )
        as Map<String, Object?>;

bool gcSchemaValid(String schema, Object? value) {
  final rule = gcWireSchemas[schema];
  return rule is Map && _valid(rule, value);
}

bool _valid(Map s, Object? v) {
  const known = {
    r'$schema',
    r'$id',
    r'$ref',
    'title',
    'description',
    'type',
    'required',
    'properties',
    'additionalProperties',
    'anyOf',
    'const',
    'enum',
    'minimum',
    'maximum',
    'minLength',
    'maxLength',
    'pattern',
    'format',
    'items',
    'minItems',
    'maxItems',
    'dependentRequired',
  };
  if (s.keys.any((k) => !known.contains(k))) return false;
  if (s.containsKey('format') && !{'uuid', 'date-time'}.contains(s['format'])) {
    return false;
  }
  if (s.containsKey(r'$ref')) {
    final ref = gcWireSchemas[s[r'$ref']];
    return ref is Map && _valid(ref, v);
  }
  if (s['anyOf'] is List &&
      !(s['anyOf'] as List).any((x) => _valid(x as Map, v))) {
    return false;
  }
  final types = s['type'];
  bool type(String t) => switch (t) {
    'object' => v is Map<String, Object?>,
    'array' => v is List,
    'string' => v is String,
    'integer' => v is int,
    'boolean' => v is bool,
    'null' => v == null,
    _ => false,
  };
  if (types is String && !type(types)) return false;
  if (types is List && !types.any((x) => x is String && type(x))) return false;
  if (s.containsKey('const') && jsonEncode(s['const']) != jsonEncode(v)) {
    return false;
  }
  if (s['enum'] is List &&
      !(s['enum'] as List).any((x) => jsonEncode(x) == jsonEncode(v))) {
    return false;
  }
  if (v is int &&
      ((s['minimum'] is num && v < (s['minimum'] as num)) ||
          (s['maximum'] is num && v > (s['maximum'] as num)))) {
    return false;
  }
  if (v is String) {
    final n = v.runes.length;
    if ((s['minLength'] is int && n < (s['minLength'] as int)) ||
        (s['maxLength'] is int && n > (s['maxLength'] as int))) {
      return false;
    }
    if (s['pattern'] is String && !RegExp(s['pattern'] as String).hasMatch(v)) {
      return false;
    }
    if (s['format'] == 'uuid' && !isUuid(v)) return false;
    if (s['format'] == 'date-time' && parseStrictUtc(v) == null) return false;
  }
  if (v is List) {
    if ((s['minItems'] is int && v.length < (s['minItems'] as int)) ||
        (s['maxItems'] is int && v.length > (s['maxItems'] as int))) {
      return false;
    }
    if (s['items'] is Map && !v.every((x) => _valid(s['items'] as Map, x))) {
      return false;
    }
  }
  if (v is Map) {
    if (s['required'] is List &&
        !(s['required'] as List).every(v.containsKey)) {
      return false;
    }
    final properties = s['properties'] as Map? ?? const {};
    if (s['additionalProperties'] == false &&
        v.keys.any((k) => !properties.containsKey(k))) {
      return false;
    }
    for (final k in v.keys) {
      if (properties[k] is Map && !_valid(properties[k] as Map, v[k])) {
        return false;
      }
    }
    if (s['dependentRequired'] is Map) {
      for (final e in (s['dependentRequired'] as Map).entries) {
        if (v.containsKey(e.key) && !(e.value as List).every(v.containsKey)) {
          return false;
        }
      }
    }
  }
  return true;
}

Object? _freeze(Object? value) {
  if (value is Map) {
    return Map<String, Object?>.unmodifiable(
      value.map((k, v) => MapEntry(k as String, _freeze(v))),
    );
  }
  if (value is List) return List<Object?>.unmodifiable(value.map(_freeze));
  return value;
}
