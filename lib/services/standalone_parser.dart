import 'native_compatibility.dart';
import '../models/report.dart';
import 'report_category.dart' as report_category;
import 'fine_estimate.dart' as fine_estimate;
import 'fine_amount_syntax.dart';
import 'case_fine_supplement.dart';
import 'law_values.dart';

// ── 상수 ─────────────────────────────────────────────────────────────────────

const _cNowStatus = {
  0: '진행',
  10: '답변완료',
  11: '일부수용',
  12: '검토중',
  // 13 은 뜻을 확인하지 못해 매핑하지 않는다(2026-10-12 사용자 지시) — 모르는 코드는 숫자 그대로, 답변 내용으로 판정.
  14: '불수용',
  15: '기타',
  20: '취하',
  30: '이송',
};
const _canonicalDoneStatuses = {'수용', '일부수용', '불수용', '기타', '답변완료', '취하', '이송'};

// 이 값이면 다른 칸(C_R_PROC_STAT_NM)·신고 상태로 보완 — 서버 parser.py 와 같은 규칙.
const _notFinalAnswerStatuses = {'진행', '처리중', '검토중'};

/// 답변 상태가 아직 끝나지 않은 값(빈 값·진행·처리중·검토중)인지.
bool _isUnresolvedAnswerStatus(String status) =>
    status.isEmpty || _notFinalAnswerStatuses.contains(status);

// DB 최적화 새 활동 판정(2026-10-17 명세 7-2, 서버 `_C_NOW_STATUS` 대응 표).
// 상세의 `C_NOW` 를 위 표로 바꾼 값 — 없으면 양수는 숫자 문자열·그 밖은 '진행'
// (파서 본문과 같은 규칙, `contracts/reparse-new-activity-vectors.json` 고정).
// 서버와 바이트 동일한 계약이므로 표·규칙을 바꾸면 계약부터 먼저 바꾼다(여기 단독 변경 금지).
Map<int, String> cNowStatusTable() => Map<int, String>.of(_cNowStatus);

int parseCNowValue(Object? rawCNow) {
  if (rawCNow is num) return rawCNow.toInt();
  return double.tryParse('${rawCNow ?? ''}'.trim())?.toInt() ?? 0;
}

String mapCNowStatus(Object? rawCNow) {
  final cNow = parseCNowValue(rawCNow);
  return _cNowStatus[cNow] ?? (cNow > 0 ? cNow.toString() : '진행');
}

/// 네트워크로 다시 받은 상세가 저장된 행보다 새 활동을 담으면 true: 매핑한 진행 단계가
/// 저장된 목록 `상태` 와 다르거나, 파싱한 `답변일` 이 저장된 `답변일` 과 다르면
/// (NULL 과 빈 문자열은 같음) 새 활동이다. 저장된 원본 재파싱 경로에는 쓰지 않는다.
bool hasReparseNewActivity({
  required String storedStatus,
  required Object? storedAnswerDate,
  required Object? detailCNow,
  required Object? parsedAnswerDate,
}) {
  if (mapCNowStatus(detailCNow) != storedStatus) return true;
  String norm(Object? v) => v == null ? '' : '$v';
  return norm(parsedAnswerDate) != norm(storedAnswerDate);
}

const _rejectKeywords = ['부득이하게', '종결합니다', '처벌이 어려운 점', '처분이 불가'];
const _warningKeywords = [
  '교통질서 안내장',
  '훈방권',
  '증거에 의해서만',
  '12대 중과실',
  '82도117',
  '관리대상으로',
  '12개 중과실',
];
const _trafficEntry = '자동차·교통위반';

(double?, double?) _officialCoordinates(
  Map<String, dynamic> data, [
  String prefix = '',
]) {
  final lat = double.tryParse('${data['${prefix}C_A_W'] ?? ''}'.trim());
  final lng = double.tryParse('${data['${prefix}C_A_E'] ?? ''}'.trim());
  if (lat == null ||
      lng == null ||
      !lat.isFinite ||
      !lng.isFinite ||
      lat < 32 ||
      lat > 39.5 ||
      lng < 124 ||
      lng > 132) {
    return (null, null);
  }
  return (lat, lng);
}

// ── 카테고리 분류 (contracts/report-categories.json, lib/services/report_category.dart) ──────────

/// 접수 메뉴 문구(`본 신고는 안전신문고 앱의 … 메뉴로 접수된 신고입니다`)에서 메뉴 이름을 읽는다.
final _entryMenuPattern = RegExp(
  r'본 신고는 안전신문고 (?:앱의|포털의) (.+?) 메뉴로 접수된 신고입니다',
);

/// 목록+상세 API 응답에서 entryValue를 추출한다.
/// sync_engine 에서 카테고리 분류용으로 사용.
String entryValueFromDetail(
  Map<String, dynamic> listData,
  Map<String, dynamic> detailData,
) {
  final content = normalizeRawPayloadText(rawContentOf(detailData));
  final m = _entryMenuPattern.firstMatch(content);
  return m?.group(1)?.trim() ?? (detailData['C_APP_GUBUN_NM'] as String? ?? '');
}

/// 상세 응답의 SSNPC 코드가 있으면 코드로, 없으면 접수 메뉴 문구로 5분류(서버 report_category.category_of 와 같음).
String categoryFromDetail(Report report, String entryValue) =>
    report_category.categoryOf(report.ssnpcCd, report.ssnpcType, entryValue);

// 과태료 판정용 주정차 진입값 목록 (카테고리와 무관하게 과태료 부여)
const _parkingFineEntries = ['불법주정차신고', '버스전용차로 위반', '쓰레기, 폐기물'];

// ── 전각 숫자 → 반각 변환 ────────────────────────────────────────────────────

String _normalizeNumbers(String s) => s
    .replaceAll('０', '0')
    .replaceAll('１', '1')
    .replaceAll('２', '2')
    .replaceAll('３', '3')
    .replaceAll('４', '4')
    .replaceAll('５', '5')
    .replaceAll('６', '6')
    .replaceAll('７', '7')
    .replaceAll('８', '8')
    .replaceAll('９', '9')
    .replaceAll('，', ',');

/// 본문 원문 정규화(서버 parser._normalize_raw_payload_text 와 같음): 줄바꿈 통일, nbsp → 공백, 전각 숫자·쉼표 → 반각, 앞뒤 공백 제거.
/// 저장하는 원문(report_raw)과 파싱 입력이 모두 이 값을 쓴다 — 서버·앱 중복 해시·변경 판정이 같아진다.
String normalizeRawPayloadText(String? value) => _normalizeNumbers(
  (value ?? '')
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .replaceAll('\u00a0', ' '),
).trim();

/// 상세 응답의 본문(C_A_CONTENTS, 비어 있으면 C_A_BODY) 원문.
String rawContentOf(Map<String, dynamic> detailData) {
  final contents = detailData['C_A_CONTENTS']?.toString() ?? '';
  return contents.isNotEmpty
      ? contents
      : (detailData['C_A_BODY']?.toString() ?? '');
}

/// 제목 앞의 분류 표기(`(교통위반) …`)를 떼어 낸 신고명.
String _parseTitleName(String rawTitle) => rawTitle.contains(')')
    ? rawTitle.split(')').sublist(1).join(')').trim()
    : rawTitle.trim();

/// 만족도조사여부(서버 crawltitle_api 와 같은 4분기) — 별점 점수가 있으면 참여 완료.
String _resolvePollStatus(int score, int cNow) {
  if (score > 0) return '참여 완료';
  if ([10, 11, 14, 15].contains(cNow)) return '참여 가능';
  if ([20, 30].contains(cNow)) return '참여 불가';
  return '답변 대기';
}

/// 목록 API 한 항목의 목록 값(서버 crawltitle_api 와 같은 규칙): 상태·신고번호·신고명·신고일(날짜만)·만족도조사여부.
Map<String, String> titleFieldsFromListItem(Map<String, dynamic> item) {
  final cNow = int.tryParse('${item['C_NOW'] ?? 0}'.split('.').first) ?? 0;
  final score =
      int.tryParse('${item['STSFDG_SCORE'] ?? 0}'.split('.').first) ?? 0;
  final title = (item['C_A_TITLE'] ?? '').toString();
  final date = (item['C_DATE'] ?? '').toString().trim();
  return {
    '상태': _cNowStatus[cNow] ?? cNow.toString(),
    '신고번호': (item['STTEMNT_NO'] ?? '').toString(),
    '신고명': _parseTitleName(title),
    '신고일': date.isEmpty ? '' : date.split(' ').first,
    '만족도조사여부': _resolvePollStatus(score, cNow),
  };
}

/// 본문의 `차량번호 : …` 한 줄에서 번호만(서버 parser.extract_car_number 와 같음). 같은 줄 안에서만 읽고 `*`·`(위` 에서 끊는다.
String extractCarNumber(String content) {
  final m = RegExp(r'차량번호[ \t]*:[ \t]*([^\n]*)').firstMatch(content);
  if (m == null) return '';
  final value = m.group(1)!.split(RegExp(r'\*|\(위')).first;
  return value.replaceAll(RegExp(r'\s+'), '');
}

/// 신고내용: 본문에서 `* 차량번호` 앞까지(서버와 같음 — 안내 문장도 지우지 않는다, 사용자 결정 2026-09-25).
String reportContentOf(String normalizedContent) =>
    normalizedContent.split(RegExp(r'\*\s*차량번호')).first.trim();

// ── 과태료 금액 → 원 단위 정수 추출 (서버 _extract_fine_amount 와 동일) ──────
// '과태료: 40,000원' 형식만 합산. '범칙금: 40,000원'은 0 반환.
// 통계의 총 과태료 합계용.

int extractFineAmount(String fineInfo, [Map<String, dynamic>? record]) =>
    fine_estimate.extractFineAmount(fineInfo, record);

// ── parse_json_details 이식 ──────────────────────────────────────────────────

/// 앱용 제출 여부의 읽기 우선순위. 맵을 고치거나 값을 채우지 않는다.
Object? _nativeSubmissionFlag({
  required String? summary,
  required Object? detail,
}) {
  if (!['Y', 'N', null].contains(summary)) {
    throw const NativeCompatibilityException(
      'native_supplement_status_unverified',
    );
  }
  if (summary != null) {
    if (detail != null && detail != summary) {
      throw const NativeCompatibilityException('native_snapshot_changed');
    }
    return summary;
  }
  // 요약이 없는 옛 raw/호출은 전용 상세의 명시값을 읽는다. 둘 다 없으면 미상(null).
  return detail;
}

/// 안전신문고 상세 API 응답 JSON을 Report 객체로 파싱.
/// [cNo]: 안전신문고 C_NO (내부 ID)
/// [listData]: 목록 API 항목 (STTEMNT_NO, C_A_TITLE, C_DATE, STSFDG_SCORE)
/// [detailData]: 상세 API 응답의 result.
/// [nativeSupplementCompletion]: 앱용 보완 제출 여부. 공식 앱과 같은 요약 splmntCmptnYn 기준(2026-11-12 사용자 결정).
/// 요약이 없으면 상세의 명시 Y/N을 읽고, 둘 다 없으면 기존 정책대로 보완 중으로 본다.
/// [supplementFiles]: 원본 envelope에서 따로 읽은 보완 첨부. 저장 원본은 바꾸지 않는다.
Report parseJsonToReport(
  Map<String, dynamic> listData,
  Map<String, dynamic> detailData, {
  String? nativeSupplementCompletion,
  List<Map<String, dynamic>> supplementFiles = const [],
}) {
  final nativeResult = detailData.containsKey('STTEMNT_IMAGE_URL_ORG');
  final nativeSubmission = nativeResult
      ? _nativeSubmissionFlag(
          summary: nativeSupplementCompletion,
          detail: detailData['SPLMNT_CMPTN_YN'],
        )
      : null;
  final cNo =
      detailData['C_NO']?.toString() ?? listData['C_NO']?.toString() ?? '';

  // ── 신고 내용 텍스트 파싱 ────────────────────────────────────────────────
  // Traffic 신고는 CRLF(\r\n)를 사용함. Dart regex의 '.'는 \r을 매치하지 않아
  // 차량번호 파싱이 실패. \r\n → \n, 단독 \r → \n 으로 정규화.
  final content = normalizeRawPayloadText(rawContentOf(detailData));

  final info = _parseSubmissionInfo(
    detailData,
    content,
    nativeResult: nativeResult,
    nativeSubmission: nativeSubmission,
  );

  // ── 신고 상태 (C_NOW) ────────────────────────────────────────────────────
  // 서버 int(float(c_now)) 와 같게 숫자·"10"·"10.0" 모두 읽고, 못 읽으면 0.
  final rawCNow = detailData['C_NOW'];
  final int cNow = parseCNowValue(rawCNow);

  // 보완요청 상태 판정 (서버 parse_json_details 동일)
  int splmntDmndNo = 0;
  final rawDmndNo = detailData['SPLMNT_DMND_NO'];
  if (rawDmndNo is num) {
    splmntDmndNo = rawDmndNo.toInt();
  } else if (rawDmndNo is String) {
    splmntDmndNo = int.tryParse(rawDmndNo) ?? 0;
  }
  final answersList = detailData['answers'] as List? ?? [];
  // 앱용 원본에는 보완 기한 종료 여부(SPLMNT_FNSH_YN)가 없어 null 이다. 2026-10-25 사용자 결정: 앱용 원본은 기한과 관계없이
  // 보완 중으로 본다. 요약 입력을 우선 읽고, 없으면 상세 명시값을 읽는다(2026-11-12 사용자 결정).
  // 포털·PC 원본은 기존 두 값이 모두 N일 때의 규칙을 그대로 쓴다.
  // 앱용 원본 표시는 safepeople_adapter 만 넣는 `STTEMNT_IMAGE_URL_ORG` 열이다.
  final splmntOpen =
      splmntDmndNo > 0 &&
      answersList.isEmpty &&
      cNow == 0 &&
      (nativeResult
          ? nativeSubmission != 'Y'
          : detailData['SPLMNT_FNSH_YN'] == 'N' &&
                detailData['SPLMNT_CMPTN_YN'] == 'N');

  final rawStatus = mapCNowStatus(cNow);
  // 답변완료 대역(C_NOW 10~19)에 답변이 있는데 상태를 못 알아보면 '처리중'으로 떨어지지 않게 한다.
  // 단, C_NOW 가 명시적으로 비종결 상태(진행·처리중·검토중, 예: 12=검토중)로 매핑되면 이 안전망이
  // 그 상태를 덮어 '답변완료'로 조기 종결시키지 않는다. 16~19처럼 매핑이 없는 코드는
  // 선택한 답변의 상태도 비종결이 아닐 때(빈 값·모르는 라벨)만 닫는다 — 아래 최종 상태 판정 참고.
  final answeredBand =
      answersList.isNotEmpty &&
      cNow >= 10 &&
      cNow <= 19 &&
      !_notFinalAnswerStatuses.contains(rawStatus);

  // ── 신고 내용 ────────────────────────────────────────────────────────────
  final reportContent = reportContentOf(content);

  // ── 처리 기관 답변 파싱 ──────────────────────────────────────────────────
  final answer = _parseLatestAnswer(detailData, rawStatus);

  // 기존 법규 인식 결과를 공통 보완기로 검증·보완한다.
  final violationLaw = parseViolationLaw(answer.content);

  final outcome = _resolveOutcome(
    rawStatus: rawStatus,
    splmntOpen: splmntOpen,
    answeredBand: answeredBand,
    entryValue: info.entryValue,
    answer: answer,
  );

  // ── 첨부파일 ─────────────────────────────────────────────────────────────
  final attachments = _extractAttachments(detailData, supplementFiles);

  // ── 제목/신고번호 ─────────────────────────────────────────────────────────
  final titleRaw =
      (detailData['C_A_TITLE'] ?? listData['C_A_TITLE'] ?? '') as String;
  final name = _parseTitleName(titleRaw);
  final reportNumber =
      (detailData['STTEMNT_NO'] ?? listData['STTEMNT_NO'] ?? '') as String;
  final dateRaw = (detailData['C_DATE'] ?? listData['C_DATE'] ?? '') as String;
  final date = dateRaw.isNotEmpty ? dateRaw.split(' ').first : '';

  // ── 만족도조사여부 (서버 crawltitle_api.py 동일 로직) + 별점 점수 ─────────────
  // 점수는 detailData → listData 순으로 fallback. 응답이 둘 다에 있을 수 있음.
  final stsfdg =
      int.tryParse(
        (detailData['STSFDG_SCORE'] ?? listData['STSFDG_SCORE'] ?? '0')
            .toString(),
      ) ??
      0;
  final pollStatus = _resolvePollStatus(stsfdg, cNow);
  // ratingCause는 별도 API(/api/v1/portal/statistics/satisfactionstatistics/score/{spp}/{phone})
  // 에서만 얻을 수 있으므로 parser 단계에서는 비움. sync_engine 에서 보강.
  final ratingValue = stsfdg > 0 ? stsfdg : null;

  // 보완요청 마지막 round 요약 (count / open / 요청자 / 일시 / 본문 / 신고자 의견).
  final supplementSummary = _summarizeLastSupplementFromJson(
    detailData,
    closedState: outcome.status != '보완요청',
    nativeSupplementCompletion: nativeSupplementCompletion,
  );

  // 분류용 원시 코드. 정규화(대문자·두 자리·빈 값은 null)만 하고 분류 자체는 하지 않는다.
  final ssnpc = report_category.normalizeCode(
    detailData['SSNPC_CD'],
    detailData['SSNPC_TYPE'],
  );

  return Report(
    id: cNo,
    reportNumber: reportNumber,
    name: name,
    date: date,
    responseDate: answer.responseDate,
    agency: answer.agency,
    agencyCode: answer.agencyCode,
    manager: answer.manager,
    status: outcome.status,
    result: rawStatus,
    fineInfo: outcome.fineInfo,
    penaltyPoints: outcome.penaltyPoints,
    carNumber: info.carNumber,
    ssnpcCd: ssnpc.ssnpcCd,
    ssnpcType: ssnpc.ssnpcType,
    law: violationLaw,
    location: info.location,
    latitude: info.latitude,
    longitude: info.longitude,
    occurrenceDate: info.occurrenceDate,
    occurrenceTime: info.occurrenceTime,
    reportContent: reportContent,
    processContent: answer.content,
    attachedPhotos: attachments.images.join('\n'),
    attachedFiles: attachments.others.join('\n'),
    supplementPhotos: attachments.supplementImages.join('\n'),
    supplementFiles: attachments.supplementOthers.join('\n'),
    mapImage: attachments.mapImage,
    pollStatus: pollStatus,
    processingFinish: outcome.finish,
    rating: ratingValue,
    supplementCount: supplementSummary.count,
    supplementOpen: supplementSummary.open,
    supplementRequester: supplementSummary.requester,
    supplementRequestedAt: supplementSummary.requestedAt,
    supplementCompletedAt: supplementSummary.completedAt,
    supplementRequest: supplementSummary.request,
    supplementOpinion: supplementSummary.opinion,
  );
}

/// 단계 1 결과: 본문·상세에서 읽은 신고 기본정보(보완 완료 덮어쓰기 반영).
class _SubmissionInfo {
  final String entryValue;
  final String carNumber;
  final String occurrenceDate;
  final String occurrenceTime;
  final String location;
  final double? latitude;
  final double? longitude;
  const _SubmissionInfo({
    required this.entryValue,
    required this.carNumber,
    required this.occurrenceDate,
    required this.occurrenceTime,
    required this.location,
    required this.latitude,
    required this.longitude,
  });
}

/// 단계 1 — 본문 메뉴·차량번호·발생일시·위반장소·좌표를 읽고, 보완 완료 값으로 덮어쓴다.
_SubmissionInfo _parseSubmissionInfo(
  Map<String, dynamic> detailData,
  String content, {
  required bool nativeResult,
  required Object? nativeSubmission,
}) {
  final entryMatch = _entryMenuPattern.firstMatch(content);
  final entryValue =
      entryMatch?.group(1)?.trim() ??
      (detailData['C_APP_GUBUN_NM'] as String? ?? '');

  var carNumber = extractCarNumber(content);

  final dateMatch = RegExp(
    r'발생일자[ \t]*:[ \t]*(\d{4}[.\-/]\d{1,2}[.\-/]\d{1,2})',
  ).firstMatch(content);
  var occurrenceDate =
      dateMatch?.group(1)?.trim().replaceAll(RegExp(r'[.\-/]'), '-') ?? '';

  final timeMatch = RegExp(
    r'발생시각[ \t]*:[ \t]*(\d{2}:\d{2})',
  ).firstMatch(content);
  var occurrenceTime = timeMatch?.group(1)?.trim() ?? '';

  // 위반장소
  // 서버 parser 처럼 빈 문자열도 "없음"으로 보고 다음 후보로 넘어간다.
  String? nonEmpty(Object? v) {
    final t = v?.toString() ?? '';
    return t.isEmpty ? null : t;
  }

  var violationLocation =
      (nonEmpty(detailData['RN_ADRES']) ??
              nonEmpty(detailData['C_A_ADD2']) ??
              '${detailData['C_A_ADDR_HEAD'] ?? ''} ${detailData['C_A_ADDR_TAIL'] ?? ''}')
          .trim();
  var (latitude, longitude) = _officialCoordinates(detailData);

  // 차량번호 우선순위(2026-10): 완료된 보완의 SPLMNT_VHRNO(아래) > 상세 응답의 VHRNO(공식 값) > 본문 정규식(기본값).
  // 실샘플: 교통위반 12건은 VHRNO 가 늘 있고 본문과 같았고, 주정차 11건은 VHRNO 가 늘 비어 있어 본문 값을 그대로 썼다.
  final vhrno = (detailData['VHRNO']?.toString() ?? '').replaceAll(
    RegExp(r'\s+'),
    '',
  );
  if (vhrno.isNotEmpty) {
    carNumber = vhrno;
  }

  // 보완 완료 시 신고 정보 갱신
  if ((detailData['SPLMNT_CMPTN_DT'] != null) &&
      (nativeResult
          ? (nativeSubmission as String?) != 'N'
          : (detailData['SPLMNT_CMPTN_YN'] as String?) != 'N')) {
    if (detailData['SPLMNT_VHRNO'] != null) {
      carNumber = (detailData['SPLMNT_VHRNO'] as String).replaceAll(
        RegExp(r'\s+'),
        '',
      );
    }
    final rawDate = (detailData['SPLMNT_DEVEL_DATE'] ?? '').toString();
    if (rawDate.length == 8) {
      occurrenceDate =
          '${rawDate.substring(0, 4)}-${rawDate.substring(4, 6)}-${rawDate.substring(6, 8)}';
    }
    final rawTime = (detailData['SPLMNT_DEVEL_TIME'] ?? '').toString();
    if (rawTime.length >= 4) {
      occurrenceTime = '${rawTime.substring(0, 2)}:${rawTime.substring(2, 4)}';
    }
    final splmntLoc =
        (nonEmpty(detailData['SPLMNT_RN_ADRES']) ??
                nonEmpty(detailData['SPLMNT_C_A_ADD2']) ??
                '')
            .trim();
    if (splmntLoc.isNotEmpty) {
      violationLocation = splmntLoc;
      (latitude, longitude) = _officialCoordinates(detailData, 'SPLMNT_');
    } else {
      final (supplementLat, supplementLng) = _officialCoordinates(
        detailData,
        'SPLMNT_',
      );
      if (supplementLat != null) {
        (latitude, longitude) = (supplementLat, supplementLng);
      }
    }
  }

  return _SubmissionInfo(
    entryValue: entryValue,
    carNumber: carNumber,
    occurrenceDate: occurrenceDate,
    occurrenceTime: occurrenceTime,
    location: violationLocation,
    latitude: latitude,
    longitude: longitude,
  );
}

/// 단계 2 결과: 최신 처리기관 답변.
class _AnswerInfo {
  final String status;
  final String agency;
  final String? agencyCode;
  final String manager;
  final String responseDate;
  final String content;
  final String finish;
  const _AnswerInfo({
    required this.status,
    required this.agency,
    required this.agencyCode,
    required this.manager,
    required this.responseDate,
    required this.content,
    required this.finish,
  });
}

/// 단계 2 — `answers` 의 최신 답변에서 상태·기관·담당자·답변일·처리내용·종결 표시를 읽는다.
_AnswerInfo _parseLatestAnswer(
  Map<String, dynamic> detailData,
  String rawStatus,
) {
  var processingStatus = '';
  var processingAgency = '';
  // 원문 기관코드(TEXT·없으면 null — '' 로 두면 DB NULL 과 합쳐진다).
  String? processingAgencyCode;
  var personInCharge = '';
  var responseDate = '';
  var processingContent = '';
  var processingFinish = 'N';

  final answers = detailData['answers'] as List? ?? [];
  if (answers.isNotEmpty) {
    final latest = answers.last as Map<String, dynamic>;
    processingStatus = latest['C_MANAGER_TYPE_NM'] as String? ?? '';
    if (_isUnresolvedAnswerStatus(processingStatus)) {
      processingStatus =
          latest['C_R_PROC_STAT_NM'] as String? ?? processingStatus;
    }
    if (_isUnresolvedAnswerStatus(processingStatus) &&
        _canonicalDoneStatuses.contains(rawStatus)) {
      processingStatus = rawStatus;
    }
    if (_canonicalDoneStatuses.contains(processingStatus)) {
      processingFinish = 'Y';
    }
    processingAgency =
        (latest['C_MANAGE_ORG_NAME'] ?? latest['C_MANAGER_TYPE_NM'] ?? '')
            as String;
    // 원문 기관코드(TEXT): 같은 선택 답변의 C_MANAGE_ORG. 7자리 영숫자·선행 0 보존, 정수 변환 금지.
    final rawCode = (latest['C_MANAGE_ORG']?.toString() ?? '').trim();
    processingAgencyCode = rawCode.isEmpty ? null : rawCode;
    personInCharge =
        (latest['C_MANAGE_MAN'] ?? latest['C_R_MOD_ID'] ?? '') as String;
    final rd = (latest['C_DATE'] ?? latest['C_R_MOD_DATE'] ?? '') as String;
    responseDate = rd.length >= 10 ? rd.substring(0, 10) : rd;
    processingContent =
        (latest['C_MANAGE_CONTENTS'] ?? latest['C_R_BODY'] ?? '') as String;
    processingContent = processingContent
        .replaceAll(RegExp(r'<[^>]+>'), '\n')
        .trim();
    processingContent = _normalizeNumbers(
      processingContent.replaceAll('\u00a0', ' '),
    );
  }

  return _AnswerInfo(
    status: processingStatus,
    agency: processingAgency,
    agencyCode: processingAgencyCode,
    manager: personInCharge,
    responseDate: responseDate,
    content: processingContent,
    finish: processingFinish,
  );
}

/// 단계 3 결과: 과태료·범칙금·종결 여부까지 확정한 상태.
class _ResolvedOutcome {
  final String status;
  final String finish;
  final String fineInfo;
  final String penaltyPoints;
  const _ResolvedOutcome({
    required this.status,
    required this.finish,
    required this.fineInfo,
    required this.penaltyPoints,
  });
}

/// 단계 3 — 과태료·범칙금을 읽고 불수용/경고/미확인을 교정한 뒤 최종 상태를 확정한다.
_ResolvedOutcome _resolveOutcome({
  required String rawStatus,
  required bool splmntOpen,
  required bool answeredBand,
  required String entryValue,
  required _AnswerInfo answer,
}) {
  final processingContent = answer.content;
  var processingStatus = answer.status;
  var processingFinish = answer.finish;

  // 과태료/범칙금
  var fineEntry = '';
  if (_parkingFineEntries.any((e) => entryValue.contains(e)) &&
      processingStatus == '수용') {
    fineEntry = '과태료';
  }

  var penaltyAmount = '';
  var penaltyPoints = '';
  // 서버 parse_json_details 와 동일. 점(.)도 숫자로 취급 (예: '40.000원')
  final penaltyMatch = RegExp(
    r'범칙금\s*([\d,.]+)\s*원[,\s]*벌점\s*(\d{0,4})\s*점',
  ).firstMatch(processingContent);
  final fineNumber = explicitFineNumber(processingContent);

  if (penaltyMatch != null) {
    penaltyAmount = '범칙금: ${penaltyMatch.group(1)}원';
    penaltyPoints = '벌점: ${penaltyMatch.group(2)}점';
  } else if (fineNumber != null) {
    penaltyAmount = '과태료: $fineNumber원';
  } else {
    penaltyAmount = fineEntry;
  }

  // 불수용 교정 및 경고 처리
  if (!['수용', '일부수용'].contains(processingStatus) &&
      _rejectKeywords.any((kw) => processingContent.contains(kw))) {
    processingStatus = '불수용';
    processingFinish = 'Y';
    penaltyAmount = '';
    penaltyPoints = '';
  } else if (penaltyAmount.isEmpty &&
      _warningKeywords.any((kw) => processingContent.contains(kw))) {
    penaltyAmount = '경고';
  } else if (penaltyAmount.isEmpty &&
      entryValue.contains(_trafficEntry) &&
      ['수용', '일부수용', '기타'].contains(processingStatus)) {
    penaltyAmount = '미확인';
  } else if (penaltyAmount.isEmpty &&
      processingStatus == '일부수용' &&
      _parkingFineEntries.any((e) => entryValue.contains(e))) {
    // 2026-09-28 사용자 결정: 주정차·버스전용차로·쓰레기 메뉴의 일부수용은 보통 과태료가 아니다 → '미확인'(과태료 미확인). 서버 parser 와 같음.
    penaltyAmount = '미확인';
  }

  // 취하 처리
  processingStatus = processingStatus.trim();
  if (rawStatus == '취하' || rawStatus == '이송') {
    processingStatus = rawStatus;
  } else if (_canonicalDoneStatuses.contains(processingStatus)) {
    // 이미 final status 를 파싱한 경우 그대로 유지
  } else if (!_canonicalDoneStatuses.contains(processingStatus) &&
      _canonicalDoneStatuses.contains(rawStatus)) {
    processingStatus = rawStatus;
  } else if (splmntOpen) {
    processingStatus = '보완요청';
  } else if (answeredBand &&
      !_notFinalAnswerStatuses.contains(processingStatus)) {
    // 답변완료 대역(2026-10, 답변완료인데 진행중으로 보이던 버그) — 새 canonical 값은 만들지 않고 '답변완료'로만 닫는다.
    // 답변이 스스로 진행·처리중·검토중이라고 밝히면 모르는 C_NOW(16~19)라도 닫지 않는다.
    processingStatus = '답변완료';
  } else {
    processingStatus = '처리중';
  }

  processingFinish = _canonicalDoneStatuses.contains(processingStatus)
      ? 'Y'
      : 'N';
  if (processingStatus == '취하') {
    penaltyAmount = '';
    penaltyPoints = '';
  }

  (processingStatus, penaltyAmount) = supplementCaseFine(
    processingStatus,
    penaltyAmount,
    processingContent,
  );

  return _ResolvedOutcome(
    status: processingStatus,
    finish: processingFinish,
    fineInfo: penaltyAmount,
    penaltyPoints: penaltyPoints,
  );
}

/// 단계 4 결과: 지도 이미지와 첨부(사진·기타, 보완 첨부 포함).
class _AttachmentInfo {
  final String mapImage;
  final List<String> images;
  final List<String> others;
  final List<String> supplementImages;
  final List<String> supplementOthers;
  const _AttachmentInfo({
    required this.mapImage,
    required this.images,
    required this.others,
    required this.supplementImages,
    required this.supplementOthers,
  });
}

/// 단계 4 — `STTEMNT_IMAGE_URL`·`ARR_C_FILES`/`files`·보완 첨부를 지도/사진/기타로 나눈다.
_AttachmentInfo _extractAttachments(
  Map<String, dynamic> detailData,
  List<Map<String, dynamic>> supplementFiles,
) {
  var mapImage = '';
  final stmntImg = detailData['STTEMNT_IMAGE_URL'] as String? ?? '';
  if (stmntImg.isNotEmpty) {
    mapImage = stmntImg.startsWith('/')
        ? 'https://www.safetyreport.go.kr$stmntImg'
        : stmntImg;
  }

  final imgLinks = <String>[];
  final otherLinks = <String>[];
  final files =
      (detailData['ARR_C_FILES'] ?? detailData['files'] ?? []) as List;

  for (final f in files.cast<Map<String, dynamic>>()) {
    var fileUrl = f['FILE_URL'] as String? ?? '';
    if (fileUrl.isEmpty) {
      final atchId = f['ATCH_FILE_ID'];
      fileUrl = atchId != null
          ? 'https://www.safetyreport.go.kr/fileDown/singo/$atchId'
          : '';
    }
    if (fileUrl.isEmpty) continue;
    if (fileUrl.startsWith('/')) {
      fileUrl = 'https://www.safetyreport.go.kr$fileUrl';
    }

    if (fileUrl.contains('MAPIMG')) {
      if (mapImage.isEmpty) mapImage = fileUrl;
      continue;
    }
    if (mapImage.isNotEmpty && fileUrl == mapImage) continue;

    final fileTy = (f['FILE_TY'] ?? '').toString();
    final origNm = (f['ORGINL_FILE_NM'] ?? '').toString().toLowerCase();
    final ext = origNm.isNotEmpty
        ? origNm.split('.').last
        : (f['FILE_EXTSN'] ?? f['EXT'] ?? '').toString().toLowerCase();

    if (['1', '3', '8'].contains(fileTy) ||
        ['jpg', 'jpeg', 'png', 'gif', 'bmp'].contains(ext)) {
      imgLinks.add(fileUrl);
    } else {
      otherLinks.add(fileUrl);
    }
  }

  final supplementImages = <String>[];
  final supplementOthers = <String>[];
  final seenAttachments = {
    ...imgLinks,
    ...otherLinks,
    if (mapImage.isNotEmpty) mapImage,
  };
  for (final file in supplementFiles) {
    final url = file['FILE_URL'] as String? ?? '';
    if (url.isEmpty || !seenAttachments.add(url)) continue;
    final name = (file['ORGINL_FILE_NM'] ?? '').toString().toLowerCase();
    final ext = name.isNotEmpty
        ? name.split('.').last
        : Uri.tryParse(url)?.path.split('.').last.toLowerCase();
    if (['1', '3', '8'].contains('${file['FILE_TY'] ?? ''}') ||
        ['jpg', 'jpeg', 'png', 'gif', 'bmp', 'webp'].contains(ext)) {
      supplementImages.add(url);
    } else {
      supplementOthers.add(url);
    }
  }

  return _AttachmentInfo(
    mapImage: mapImage,
    images: imgLinks,
    others: otherLinks,
    supplementImages: supplementImages,
    supplementOthers: supplementOthers,
  );
}

/// 보완요청 마지막 round 요약 (count / open / 요청자 / 일시 / 본문 / 신고자 의견).
class _SupplementSummary {
  final int count;
  final bool open;
  final String requester;
  final String requestedAt;
  final String completedAt;
  final String request;
  final String opinion;
  const _SupplementSummary({
    required this.count,
    required this.open,
    required this.requester,
    required this.requestedAt,
    required this.completedAt,
    required this.request,
    required this.opinion,
  });

  static const empty = _SupplementSummary(
    count: 0,
    open: false,
    requester: '',
    requestedAt: '',
    completedAt: '',
    request: '',
    opinion: '',
  );
}

String _formatSupplementEpoch(dynamic epoch) {
  if (epoch == null) return '';
  int? ms;
  if (epoch is num) ms = epoch.toInt();
  if (epoch is String) ms = int.tryParse(epoch);
  if (ms == null || ms <= 0) return '';
  final dt = DateTime.fromMillisecondsSinceEpoch(ms);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${dt.year}-${two(dt.month)}-${two(dt.day)} '
      '${two(dt.hour)}:${two(dt.minute)}:${two(dt.second)}';
}

/// API JSON 응답에서 "마지막 보완 round" 1건을 추출하고 사용자 표시용 필드로 압축.
/// 서버 `_build_last_supplement_round_from_json` + `_build_supplement_summary` 와 동등.
///
/// [closedState] true 면 신고 자체가 종결 (취하/답변완료 등) 이라 미응답 round 도 강제로 닫힌 것으로 본다.
_SupplementSummary _summarizeLastSupplementFromJson(
  Map<String, dynamic> detailData, {
  bool closedState = false,
  String? nativeSupplementCompletion,
}) {
  int dmndNo = 0;
  final raw = detailData['SPLMNT_DMND_NO'];
  if (raw is num) {
    dmndNo = raw.toInt();
  } else if (raw is String) {
    dmndNo = int.tryParse(raw) ?? 0;
  }

  final dmndContents = (detailData['SPLMNT_DMND_CONTENTS'] ?? '').toString();
  final cmptnDt = detailData['SPLMNT_CMPTN_DT'];
  if (dmndNo <= 0 && dmndContents.isEmpty && cmptnDt == null) {
    return _SupplementSummary.empty;
  }

  final requester = (detailData['SPLMNT_RQSTR'] ?? '').toString().trim();
  final requestedAt = _formatSupplementEpoch(detailData['SPLMNT_DMND_DT']);
  final nativeResult = detailData.containsKey('STTEMNT_IMAGE_URL_ORG');
  // 앱용 이력의 완료 시각은 사용자가 보완 자료를 제출한 시각이다. 포털/PC 표시는 그대로 둔다.
  final completedAt = _formatSupplementEpoch(
    detailData[nativeResult ? 'SPLMNT_CMPTN_DT' : 'SPLMNT_FNSH_DT'],
  );
  final content = dmndContents.trim();

  // 처리상태의 앱용 미완료 규칙과 같은 입력을 쓴다. 기한을 모르는 null도 보완 중이다.
  final isOpenRaw = nativeResult
      ? _nativeSubmissionFlag(
              summary: nativeSupplementCompletion,
              detail: detailData['SPLMNT_CMPTN_YN'],
            ) !=
            'Y'
      : detailData['SPLMNT_FNSH_YN'] == 'N' &&
            detailData['SPLMNT_CMPTN_YN'] == 'N';
  final isOpen = isOpenRaw && !closedState;
  final opinion = isOpen
      ? ''
      : (detailData['SPLMNT_ANS_CONTENTS'] ?? '').toString().trim();

  return _SupplementSummary(
    // 요청 번호가 없어도 round 가 있으면(요청 내용 또는 완료 시각) 1회 — 서버와 같음
    count: dmndNo > 0 ? dmndNo : 1,
    open: isOpen,
    requester: requester,
    requestedAt: requestedAt,
    completedAt: completedAt,
    request: content,
    opinion: opinion,
  );
}
