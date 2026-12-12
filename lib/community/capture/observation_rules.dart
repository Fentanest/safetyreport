// 커뮤니티 공유 DTO 규칙 (contracts/community-ingest/observation.md 2).
//
// 순수 함수만 둔다. DB·파일·시계는 community_capture.dart 가 담당한다.
// PC `services/parser.py` → 어댑터 입력 키와 같은 의미다.
library;

import '../../services/fine_estimate.dart' as fine_estimate;
import '../../services/report_category.dart' as report_category;

/// 문자열 정리 clean(s, n): 제어문자·연속 공백 → 공백 하나, 앞뒤 제거, 코드포인트 n자.
String? cleanString(Object? value, int n) {
  if (value is! String) return null;
  final out = StringBuffer();
  var pendingSpace = false;
  for (final rune in value.runes) {
    final isWs = _isWhitespace(rune) || _isControl(rune);
    if (isWs) {
      pendingSpace = true;
      continue;
    }
    if (pendingSpace && out.isNotEmpty) out.write(' ');
    pendingSpace = false;
    out.writeCharCode(rune);
  }
  var s = out.toString();
  if (s.isEmpty) return null;
  final runes = s.runes.toList(growable: false);
  if (runes.length > n) s = String.fromCharCodes(runes.sublist(0, n));
  return s.isEmpty ? null : s;
}

bool _isControl(int rune) => (rune >= 0x00 && rune <= 0x1F) || rune == 0x7F;

/// 원문 기관코드 계약 상한(observation.md — 서버 edge·DB·JSON 스키마·PC와 동일, 1:1).
const int agencyCodeLimit = 32;

/// 길이 초과 원문 기관코드의 명시적 거절 사유(조용히 null 로 버리지 않음 — 낮음-1).
const String agencyCodeTooLong = 'source_agency_code_too_long';

/// 원문 기관코드 정리: 공백 정리만 하고 자르지 않는다.
///
/// 길이 상한 초과여도 여기서 null 로 버리지 않는다(조용한 손실 금지).
/// 전송 payload 에는 상한 이내일 때만 싣고([payloadAgencyCode]), 초과분은
/// capture() 가 journal/outbox 에 명시적 사유로 기록한다.
String? cleanCode(Object? value) {
  if (value is! String) return null;
  final out = StringBuffer();
  var pendingSpace = false;
  for (final rune in value.runes) {
    final isWs = _isWhitespace(rune) || _isControl(rune);
    if (isWs) {
      pendingSpace = true;
      continue;
    }
    if (pendingSpace && out.isNotEmpty) out.write(' ');
    pendingSpace = false;
    out.writeCharCode(rune);
  }
  final s = out.toString();
  return s.isEmpty ? null : s;
}

/// 정리된 원문 기관코드가 계약 상한을 초과하는지.
bool isAgencyCodeTooLong(Object? value) {
  final cleaned = cleanCode(value);
  if (cleaned == null) return false;
  return cleaned.runes.length > agencyCodeLimit;
}

/// 전송 payload 용 기관코드: 상한 이내의 정리 원문, 초과·없음은 null.
///
/// 초과분을 null 로 두는 것은 전송 형태 안전장치이며, 명시적 거절 기록은
/// capture() 가 담당한다(조용한 손실이 아님).
String? payloadAgencyCode(Object? value) {
  final cleaned = cleanCode(value);
  if (cleaned == null || cleaned.runes.length > agencyCodeLimit) return null;
  return cleaned;
}

bool _isWhitespace(int rune) {
  if (rune == 0x20 ||
      rune == 0x09 ||
      rune == 0x0A ||
      rune == 0x0B ||
      rune == 0x0C ||
      rune == 0x0D) {
    return true;
  }
  return rune == 0x85 ||
      rune == 0xA0 ||
      rune == 0x1680 ||
      (rune >= 0x2000 && rune <= 0x200A) ||
      rune == 0x2028 ||
      rune == 0x2029 ||
      rune == 0x202F ||
      rune == 0x205F ||
      rune == 0x3000;
}

/// 처리상태 → 공유 status. 표에 없으면 other.
String mapStatus(String? cleaned) {
  switch (cleaned) {
    case '수용':
      return 'accepted';
    case '일부수용':
      return 'partial';
    case '불수용':
      return 'rejected';
    case '답변완료':
    case '기타':
      return 'completed_unknown';
    case '취하':
      return 'withdrawn';
    case '이송':
      return 'transferred';
    case '보완요청':
      return 'supplement';
    case '처리중':
      return 'processing';
    default:
      return 'other';
  }
}

/// eligible = status ∈ {accepted, partial, rejected, completed_unknown}.
bool isEligibleStatus(String status) =>
    status == 'accepted' ||
    status == 'partial' ||
    status == 'rejected' ||
    status == 'completed_unknown';

/// category(observation-v5): 분류 코드가 있으면 코드로, 없으면 entry_value 로 5분류(contracts/report-categories.json,
/// PC community_capture.build_payload 와 같음).
String categoryOf(String? entryValue, {Object? ssnpcCd, Object? ssnpcType}) =>
    report_category.categoryOf(ssnpcCd, ssnpcType, entryValue ?? '');

/// 날짜 day(s): 앞 10자 YYYY-MM-DD 그대로, YYYY.MM.DD → 하이픈,
/// 8자리 YYYYMMDD → 하이픈 삽입. 실제 달력 날짜가 아니면 null.
String? parseDay(Object? value) {
  if (value == null) return null;
  final s = value.toString().trim();
  if (s.isEmpty) return null;
  String? cand;
  var m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(s);
  if (m != null) {
    cand = '${m[1]}-${m[2]}-${m[3]}';
  } else if ((m = RegExp(r'^(\d{4})\.(\d{2})\.(\d{2})').firstMatch(s)) !=
      null) {
    cand = '${m![1]}-${m[2]}-${m[3]}';
  } else if ((m = RegExp(r'^(\d{4})(\d{2})(\d{2})').firstMatch(s)) != null) {
    cand = '${m![1]}-${m[2]}-${m[3]}';
  } else {
    return null;
  }
  return _isValidDate(cand) ? cand : null;
}

bool _isValidDate(String cand) {
  final y = int.parse(cand.substring(0, 4));
  final m = int.parse(cand.substring(5, 7));
  final d = int.parse(cand.substring(8, 10));
  if (m < 1 || m > 12 || d < 1) return false;
  const dim = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  var max = dim[m - 1];
  if (m == 2 && (y % 4 == 0 && (y % 100 != 0 || y % 400 == 0))) max = 29;
  return d <= max;
}

/// 금액 확정 규칙. (kind, confirmedWon) — kind 는 문법 불일치여도 앞머리로 판정.
///
/// 계약(observation.md): 앞머리 `범칙금` → penalty, `과태료` → fine, 그 밖 → unknown.
/// `combined` 는 예약값이라 만들지 않는다(PC `_parse_amount` 와 같음, 2026-10-16). 예전 모바일은 두 낱말이
/// 함께 있으면 combined 를 냈다 — 그 journal 은 [refreshFineEstimate] 가 [isLegacyCombinedKind] 로 같은 판정으로 본다.
({String kind, int? confirmedWon}) parseAmount(
  Object? value, [
  Map<String, dynamic>? record,
]) {
  final raw = value is String ? value.trim() : '';
  final String kind;
  if (raw.startsWith('범칙금')) {
    kind = 'penalty';
  } else if (raw.startsWith('과태료')) {
    kind = 'fine';
  } else {
    kind = 'unknown';
  }
  if (kind == 'unknown') return (kind: kind, confirmedWon: null);
  final m = RegExp(
    '^(과태료|범칙금):\\s*(${fine_estimate.amountTokenPattern})\\s*원\$',
  ).firstMatch(raw);
  if (m == null) return (kind: kind, confirmedWon: null);
  final won = fine_estimate.parseAmountNumber(
    m[2]!,
    kind == 'fine' ? fine_estimate.legalFineAmounts(record) : const [],
  );
  if (won == null || won > 100000000) {
    return (kind: kind, confirmedWon: null);
  }
  return (kind: kind, confirmedWon: won);
}

int? parsePenaltyPoints(Object? value) {
  final raw = value is String ? value.trim() : '';
  final m = RegExp(r'^벌점:\s*([0-9]{1,4})\s*점$').firstMatch(raw);
  if (m == null) return null;
  final v = int.parse(m[1]!);
  return v <= 1000 ? v : null;
}

/// 처분 구분. rejected → none, 아니면 금액 앞머리·경고.
String dispositionOf(String status, Object? penaltyAmount) {
  if (status == 'rejected') return 'none';
  final raw = penaltyAmount is String ? penaltyAmount.trim() : '';
  if (raw.startsWith('범칙금')) return 'penalty';
  if (raw.startsWith('과태료')) return 'fine';
  if (raw.startsWith('경고')) return 'warning';
  return 'unknown';
}

/// double 의 최단 왕복 10진 문자열 (지수 표기 없음, 소수점 없으면 .0).
String formatDouble(double v) {
  var s = v.toString();
  if (s.contains('e') || s.contains('E')) s = _expandExponent(s);
  if (!s.contains('.')) s = '$s.0';
  return s;
}

String _expandExponent(String s) {
  var neg = false;
  if (s.startsWith('-')) {
    neg = true;
    s = s.substring(1);
  }
  final parts = s.split(RegExp('[eE]'));
  final exp = int.parse(parts[1]);
  final mantissa = parts[0].split('.');
  final intPart = mantissa[0];
  final fracPart = mantissa.length > 1 ? mantissa[1] : '';
  final digits = '$intPart$fracPart';
  final pointPos = intPart.length + exp;
  String out;
  if (pointPos <= 0) {
    out = '0.${'0' * (-pointPos)}$digits';
  } else if (pointPos >= digits.length) {
    out = '$digits${'0' * (pointPos - digits.length)}';
  } else {
    out = '${digits.substring(0, pointPos)}.${digits.substring(pointPos)}';
  }
  out = out.replaceAll(RegExp(r'(\.\d*?)0+$'), r'$1');
  out = out.replaceAll(RegExp(r'\.$'), '');
  return neg ? '-$out' : out;
}

double? parseGeoDouble(Object? value) {
  if (value == null) return null;
  if (value is num) {
    final v = value.toDouble();
    return v.isFinite ? v : null;
  }
  if (value is String) {
    if (value.trim().isEmpty) return null;
    final v = double.tryParse(value.trim());
    if (v == null || !v.isFinite) return null;
    return v;
  }
  return null;
}

/// fine_estimate(observation-v5(fine_estimate 추가), 2026-10-12): 추정 과태료. local_statistics.dart 가
/// '추정 대상'(과태료 처분인데 금액을 못 읽음)으로 세는 조건과 같은 입력으로
/// `fine_estimate.estimateIfUnknown` 을 그대로 호출한다(판정 로직을 여기서 다시 만들지 않음).
/// 일반 캡처([buildPayload])와 재전송·사진 보충([refreshFineEstimate])이 같은 레코드를 만든다
/// (PC community_capture._fine_record 와 같음 — category 는 분류 코드·접수 메뉴로 계산한 값).
Map<String, dynamic> _fineRecord(Map<String, Object?> input, String category) => {
  'category': category,
  'entry_value': input['entry_value'] is String ? input['entry_value'] : '',
  'ssnpc_cd': input['ssnpc_cd'],
  'ssnpc_type': input['ssnpc_type'],
  '신고명': input['report_name'],
  '위반법규': input['violation_law'],
  '차량번호': input['car_number'],
  '사진_첫촬영': input['photo_first_capture'],
  '사진_끝촬영': input['photo_last_capture'],
  '발생시각': input['occurrence_time'],
};

String _inputCategory(Map<String, Object?> input) => categoryOf(
  input['entry_value']?.toString(),
  ssnpcCd: input['ssnpc_cd'],
  ssnpcType: input['ssnpc_type'],
);

/// 대상이 아니거나 규칙이 없으면 null(호출자가 키 자체를 뺀다 — null 로 넣지 않음).
Map<String, Object?>? _fineEstimateField(
  Map<String, Object?> input,
  Map<String, dynamic> record,
) {
  final fineRaw = input['penalty_amount']?.toString() ?? '';
  final result = fine_estimate.estimateIfUnknown(fineRaw, record);
  if (result == null) return null;
  final won = result['amount'];
  final rule = result['rule'];
  if (won is! int || won < 1 || won > 100000000 || rule is! String) {
    return null;
  }
  return <String, Object?>{
    'won': won,
    'rule': rule,
    'rule_version': fine_estimate.ruleVersion,
  };
}

/// 예전 모바일 파서가 같은 원문에서 낸 `combined`(두 낱말이 함께 있는 원문)인지. 재전송·사진 보충이 그런 journal 을
/// 금액 판정 불일치로 보지 않게 한다(journal amount 는 보존 — 다음 실시간 수집 때만 kind 가 바뀐다).
/// PC `_is_legacy_combined_kind` 와 같다.
bool isLegacyCombinedKind(Object? journalKind, Object? rawAmount) {
  final raw = rawAmount is String ? rawAmount.trim() : '';
  return journalKind == 'combined' &&
      raw.contains('범칙금') &&
      raw.contains('과태료');
}

/// 재전송·사진 보충: journal 최신 payload 를 보존하고 fine_estimate 만 일반 캡처와 같은 판정으로 다시 정한다
/// (PC community_capture._backfill_payload 와 1:1).
///
/// [input] 은 개인 DB 현재 행의 어댑터 입력(범칙금_과태료 원문·위반법규 포함)이다. 그 원문을 지금 규칙으로
/// 읽은 금액 판정(amount.kind·confirmed_won, disposition)이 journal 의 것과 같을 때만 [buildPayload] 와 같은
/// `estimateIfUnknown` 을 적용한다. 다르면(개인 저장 지연, 금액표 보정으로 확정 금액이 새로 읽힘) 추정을
/// 싣지 않는다(PROJECT_RULES). journal 의 amount 는 바꾸지 않는다(확정 금액 갱신은 다음 실시간 수집).
Map<String, Object?> refreshFineEstimate(
  Map<String, Object?> latestPayload,
  Map<String, Object?> input,
) {
  final payload = Map<String, Object?>.from(latestPayload)
    ..remove('fine_estimate');
  final record = _fineRecord(input, _inputCategory(input));
  final current = parseAmount(input['penalty_amount'], record);
  final amount = payload['amount'];
  final journalStatus = payload['status']?.toString() ?? 'other';
  if (amount is! Map ||
      amount['confirmed_won'] != current.confirmedWon ||
      (amount['kind'] != current.kind &&
          !isLegacyCombinedKind(amount['kind'], input['penalty_amount'])) ||
      payload['disposition'] !=
          dispositionOf(journalStatus, input['penalty_amount'])) {
    return payload;
  }
  final fineEstimate = _fineEstimateField(input, record);
  if (fineEstimate != null) payload['fine_estimate'] = fineEstimate;
  return payload;
}

/// observation.md — 어댑터 입력 → 공유 payload (순수 함수).
///
/// 어댑터 입력 키: processing_status, penalty_amount, report_date, response_date,
/// processing_agency, agency_code, person_in_charge, car_number, violation_location,
/// entry_value, penalty_points, violation_law, geocode{status, lat, lng}.
Map<String, Object?> buildPayload(Map<String, Object?> input) {
  final statusRaw = cleanString(input['processing_status'], 40);
  final status = mapStatus(statusRaw);
  final eligible = isEligibleStatus(status);
  final category = _inputCategory(input);
  final fineRecord = _fineRecord(input, category);
  final amount = parseAmount(input['penalty_amount'], fineRecord);
  final reportDate = parseDay(input['report_date']);
  final responseDay = parseDay(input['response_date']);
  final completedDate = eligible ? responseDay : null;

  final geo = input['geocode'];
  double? lat;
  double? lng;
  var geoOk = false;
  if (geo is Map) {
    if ((geo['status']?.toString() ?? '') == 'ok') {
      lat = parseGeoDouble(geo['lat']);
      lng = parseGeoDouble(geo['lng']);
      geoOk =
          lat != null &&
          lng != null &&
          lat >= 32 &&
          lat <= 39.5 &&
          lng >= 124 &&
          lng <= 132;
    }
  }
  final location = geoOk
      ? <String, Object?>{
          'lat': formatDouble(lat!),
          'lng': formatDouble(lng!),
          'source': 'geocode',
        }
      : <String, Object?>{'lat': null, 'lng': null, 'source': 'none'};

  final payload = <String, Object?>{
    'address': cleanString(input['violation_location'], 200),
    'agency_name': cleanString(input['processing_agency'], 200),
    'amount': <String, Object?>{
      'confirmed_won': amount.confirmedWon,
      'kind': amount.kind,
      'penalty_points': parsePenaltyPoints(input['penalty_points']),
    },
    'category': category,
    'completed_date': completedDate,
    'disposition': dispositionOf(status, input['penalty_amount']),
    'location': location,
    'manager_name': cleanString(input['person_in_charge'], 160),
    'report_date': reportDate,
    'status': status,
    'status_raw': statusRaw,
    'vehicle_raw': cleanString(input['car_number'], 64),
    'violation_law': cleanString(input['violation_law'], 60),
    'rating':
        input['rating'] is int &&
            (input['rating'] as int) >= 1 &&
            (input['rating'] as int) <= 5
        ? input['rating']
        : null,
    // v3: 원문 기관코드 그대로(TEXT·선행 0 보존). 신규 형식도 자르지 않고, 없으면 null.
    // 상한 초과분은 여기서 null 로 두되(전송 형태 안전), capture() 가 명시적
    // 사유(blocked:source_agency_code_too_long)로 기록한다 — 조용히 버리지 않음.
    'source_agency_code': payloadAgencyCode(input['agency_code']),
  };
  // observation-v5(fine_estimate 추가): 대상일 때만 키를 넣는다(null 금지, 대상 아니면 payload·해시가 바뀌지 않음).
  final fineEstimate = _fineEstimateField(input, fineRecord);
  if (fineEstimate != null) {
    payload['fine_estimate'] = fineEstimate;
  }
  return payload;
}

/// payload 가 eligible 인지 (amount.status 기준이 아니라 status 기준).
bool payloadEligible(Map<String, Object?> payload) =>
    isEligibleStatus(payload['status']?.toString() ?? 'other');
