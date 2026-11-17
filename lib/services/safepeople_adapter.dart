// App read responses -> existing parser input. Python parity: safepeople_adapter.py.
// No I/O. Unknown required fields request the existing portal path.
import 'standalone_parser.dart' show parseJsonToReport;
import 'dart:convert';
import 'native_compatibility.dart';
export 'native_compatibility.dart' show NativeCompatibilityException;

const safepeopleSourceApi = 'safepeople-app-v1';
Never _fail(String code) => throw NativeCompatibilityException(code);

String _text(Object? value) {
  if (value == null) return '';
  if (value is Map || value is List || value is bool) {
    _fail('native_invalid_scalar');
  }
  return '$value';
}

String appText(Object? value) => _text(value)
    .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
    .replaceAll('\r\n', '\n')
    .replaceAll('\r', '\n');

String _reportText(Object? value) {
  final text = _text(value);
  final plain = text.replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '');
  if (RegExp(
    r'<\s*/?[A-Za-z][^>]*>|&(?:amp|lt|gt|quot|apos|nbsp|#\d+|#x[0-9A-Fa-f]+);',
  ).hasMatch(plain)) {
    _fail('native_text_format_unverified');
  }
  return appText(text);
}

Object? _date(Object? value, {bool epoch = false}) {
  if (value == null || value == '') return epoch ? null : '';
  final text = _text(value);
  if (![8, 12, 14].contains(text.length) ||
      !RegExp(r'^\d+$').hasMatch(text) ||
      (epoch && text.length < 12)) {
    _fail('native_invalid_date');
  }
  int part(int a, int b) => int.parse(text.substring(a, b));
  final y = part(0, 4), m = part(4, 6), d = part(6, 8);
  final h = text.length >= 12 ? part(8, 10) : 0;
  final min = text.length >= 12 ? part(10, 12) : 0;
  final s = text.length == 14 ? part(12, 14) : 0;
  final local = DateTime.utc(y, m, d, h, min, s);
  if (y < 1 ||
      local.year != y ||
      local.month != m ||
      local.day != d ||
      local.hour != h ||
      local.minute != min ||
      local.second != s) {
    _fail('native_invalid_date');
  }
  if (epoch) {
    return local.subtract(const Duration(hours: 9)).millisecondsSinceEpoch;
  }
  final day =
      '${text.substring(0, 4)}-${text.substring(4, 6)}-${text.substring(6, 8)}';
  return text.length == 8
      ? day
      : '$day ${text.substring(8, 10)}:${text.substring(10, 12)}';
}

String _fileUrl(Object? value) {
  final text = _text(value);
  if (text.isEmpty) return '';
  if (RegExp(r'[\x00-\x20]').hasMatch(text) ||
      text.contains('\\') ||
      text.startsWith('//') ||
      (text.contains('://') && !text.startsWith('https://'))) {
    _fail('native_invalid_file_url');
  }
  final url = text.startsWith('https://')
      ? text
      : 'https://m.safetyreport.go.kr/${text.replaceFirst(RegExp(r'^/+'), '')}';
  final uri = Uri.tryParse(url);
  if (uri == null ||
      uri.scheme != 'https' ||
      !['m.safetyreport.go.kr', 'www.safetyreport.go.kr'].contains(uri.host) ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      uri.hasQuery ||
      uri.port != 443) {
    _fail('native_invalid_file_url');
  }
  return url;
}

/// 앱이 주는 다음·카카오 정적 지도 이미지 주소(2026-10-24 사용자 결정: 포털 저장 사본 대신 원래 주소를 쓴다).
/// 실측 형태: `https://spi.map.kakao.com/map2/map/imageservice?…`, `http://map2.daum.net/map/imageservice?…`.
String _mapUrl(Object? value) {
  final text = _text(value);
  final uri = Uri.tryParse(text);
  const hosts = {'spi.map.kakao.com': '/map2/', 'map2.daum.net': '/map/'};
  final prefix = uri == null ? null : hosts[uri.host];
  if (uri != null &&
      prefix != null &&
      (uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.userInfo.isEmpty &&
      !uri.hasPort &&
      !uri.hasFragment &&
      uri.path.startsWith(prefix)) {
    return text;
  }
  return _fileUrl(value);
}

Object? sanitizeNative(Object? value) {
  if (value is String) {
    final units = value.codeUnits;
    for (var i = 0; i < units.length; i++) {
      final unit = units[i];
      if (unit == 0) _fail('native_raw_invalid');
      if (unit >= 0xd800 && unit <= 0xdbff) {
        if (++i >= units.length || units[i] < 0xdc00 || units[i] > 0xdfff) {
          _fail('native_raw_invalid');
        }
      } else if (unit >= 0xdc00 && unit <= 0xdfff) {
        _fail('native_raw_invalid');
      }
    }
  }
  if (value is num && !value.isFinite) _fail('native_raw_invalid');
  if (value is List) return value.map(sanitizeNative).toList();
  if (value is! Map) return value;
  const removed = {
    'cid',
    'cname',
    'cemail',
    'cphone',
    'cphone2',
    'cbirth',
    'cpass',
    'password',
    'accesstoken',
    'capabilitytoken',
    'jwtclientversion',
    'capabilityclientversion',
    'deviceid',
  };
  final cleaned = <String, dynamic>{};
  for (final entry in value.entries) {
    if (entry.key is! String) _fail('native_raw_invalid');
    final key = (entry.key as String)
        .replaceAll(RegExp(r'[_-]'), '')
        .toLowerCase();
    if (removed.contains(key) ||
        key.endsWith('token') ||
        key.endsWith('tokens')) {
      continue;
    }
    sanitizeNative(entry.key);
    cleaned[entry.key as String] = sanitizeNative(entry.value);
  }
  return cleaned;
}

Map<String, dynamic>? nativeEvidenceForReport(
  String id,
  Map<String, dynamic>? previous,
) {
  if (previous == null) return null;
  final found = <String, dynamic>{};
  for (final pair in const {'result': 'C_NO', 'stored_record': 'ID'}.entries) {
    final value = previous[pair.key];
    if (value is Map && _text(value[pair.value]) == id) found[pair.key] = value;
  }
  return found.isEmpty ? null : found;
}

/// 답변별 기관코드 출처: `native`(앱 응답) / `stored_answer`(같은 신고의 기존 원문) / `instt_search`(기관 이름 검색) /
/// `portal_answer`(이름 검색으로 못 찾아 포털로 받은 다른 신고의 같은 기관명 답변 코드).
const agencyCodeSourceNative = 'native';
const agencyCodeSourceStored = 'stored_answer';
const agencyCodeSourceLearned = 'portal_answer';
const agencyCodeSourceSearch = 'instt_search';

List<Map<String, dynamic>> _answers(
  Map<String, dynamic> detail,
  Map<String, dynamic>? previous, {
  Map<String, String> searchedCodes = const {},
  Map<String, String> learnedCodes = const {},
  List<String>? sources,
  Set<String>? missingNames,
}) {
  final values = detail['answerList'];
  if (values is! List) _fail('native_missing_answers');
  final previousResult = previous?['result'];
  final old = previousResult is Map && previousResult['answers'] is List
      ? previousResult['answers'] as List
      : const [];
  const fields = {
    'cNo': 'C_NO',
    'cRelation': 'C_RELATION',
    'cManageOrgName': 'C_MANAGE_ORG_NAME',
    'cManageMan': 'C_MANAGE_MAN',
    'cManagerTypeName': 'C_MANAGER_TYPE_NM',
    'cManageContentsSub': 'C_MANAGE_CONTENTS',
    'cResultContents': 'C_RESULT_CONTENTS',
    'cResultContents2': 'C_RESULT_CONTENTS2',
    'cResultType': 'C_RESULT_TYPE',
    'cResultType2': 'C_RESULT_TYPE2',
    'cResultDate': 'C_RESULT_DATE',
    'cResultDate2': 'C_RESULT_DATE2',
  };
  final result = <Map<String, dynamic>>[];
  for (final value in values) {
    if (value is! Map ||
        ![
          'cDate',
          'cManageOrgName',
          'cManageMan',
          'cManagerTypeName',
          'cManageContentsSub',
        ].every(value.containsKey)) {
      _fail('native_incomplete_answer');
    }
    final mapped = <String, dynamic>{
      for (final entry in fields.entries)
        if (value.containsKey(entry.key))
          entry.value: appText(value[entry.key]),
      'C_DATE': _date(value['cDate']),
    };
    var code = _text(value['cManageOrg']).trim();
    var source = agencyCodeSourceNative;
    if (code.isEmpty) {
      source = agencyCodeSourceStored;
      const fingerprint = [
        'C_NO',
        'C_RELATION',
        'C_DATE',
        'C_MANAGE_ORG_NAME',
        'C_MANAGE_MAN',
        'C_MANAGER_TYPE_NM',
        'C_MANAGE_CONTENTS',
        'C_RESULT_CONTENTS',
        'C_RESULT_CONTENTS2',
      ];
      final codes = <String>{
        for (final item in old)
          if (item is Map &&
              fingerprint.every((k) {
                final left = appText(item[k]).trim(),
                    right = appText(mapped[k]).trim();
                return k == 'C_DATE'
                    ? left.split(' ').first == right.split(' ').first
                    : left == right;
              }) &&
              _text(item['C_MANAGE_ORG']).trim().isNotEmpty)
            _text(item['C_MANAGE_ORG']).trim(),
      };
      if (codes.length == 1) code = codes.single;
    }
    final stored = previous?['stored_record'];
    final report = detail['singoList'];
    if (code.isEmpty &&
        values.length == 1 &&
        stored is Map &&
        report is Map &&
        stored['종결여부'] == 'Y' &&
        [
          '10',
          '11',
          '14',
          '15',
          '16',
          '17',
          '18',
          '19',
          '20',
          '30',
        ].contains(_text(report['cNow']))) {
      final candidate = parseJsonToReport({}, {
        'C_NO': report['cNo'],
        'C_NOW': report['cNow'],
        'C_A_CONTENTS': appText(report['cAContents']),
        'answers': [mapped],
      });
      final fields = {
        '처리기관': candidate.agency,
        '담당자': candidate.manager,
        '답변일': candidate.responseDate,
        '처리내용': candidate.processContent,
        '처리상태': candidate.status,
      };
      if (candidate.processingFinish == 'Y' &&
          fields.entries.every((e) => _text(stored[e.key]) == e.value)) {
        code = _text(stored['처리기관코드']).trim();
      }
    }
    if (code.isEmpty) {
      final name = appText(value['cManageOrgName']).trim();
      final searched = searchedCodes[name] ?? '';
      final learned = learnedCodes[name] ?? '';
      if (searched.isNotEmpty) {
        code = searched;
        source = agencyCodeSourceSearch;
      } else if (learned.isNotEmpty) {
        code = learned;
        source = agencyCodeSourceLearned;
      } else if (missingNames != null && name.isNotEmpty) {
        missingNames.add(name);
      } else {
        _fail('native_agency_code_unverified');
      }
    }
    mapped['C_MANAGE_ORG'] = code;
    sources?.add(source);
    result.add(mapped);
  }
  return result;
}

/// 앱 응답·같은 신고의 기존 원문으로 기관코드를 못 정한 답변의 기관 전체명. 이 이름들은 기관 이름 검색으로 찾는다.
/// 기관명조차 없는 답변은 검색할 수 없으므로 실패(포털 보강)한다.
Set<String> nativeAgencyNamesToSearch(
  Map<String, dynamic> detail,
  Map<String, dynamic>? previous,
) {
  final report = detail['singoList'];
  if (report is! Map) _fail('native_missing_report');
  final missing = <String>{};
  _answers(
    detail,
    nativeEvidenceForReport(_text(report['cNo']), previous),
    missingNames: missing,
  );
  return missing;
}

/// 첨부 이름 → 주소 인덱스. 마지막 경로 조각을 우선하고 유일한 포함 일치만
/// 허용한다. 저장용 정규화와 일시적인 영상 토큰 조회가 같은 규칙을 쓴다.
List<int> nativeAttachmentIndices(List names, List urls) {
  if (names.length != urls.length) _fail('native_attachment_mismatch');
  final used = <int>{};
  return [
    for (final value in names)
      (() {
        final name = _text(value);
        var matches = [
          for (var i = 0; i < urls.length; i++)
            if (name.isNotEmpty &&
                _text(urls[i]).split('?').first.split('/').last == name)
              i,
        ];
        if (matches.isEmpty) {
          matches = [
            for (var i = 0; i < urls.length; i++)
              if (name.isNotEmpty && _text(urls[i]).contains(name)) i,
          ];
        }
        if (matches.length != 1 || !used.add(matches.single)) {
          _fail('native_attachment_mismatch');
        }
        return matches.single;
      })(),
  ];
}

/// 앱용 원본의 보완 제출 여부는 요약 splmntCmptnYn 기준이다.
/// 공식 앱과 같은 기준(2026-11-12 사용자 결정). raw/result 맵은 고쳐 쓰지 않는다.
/// 요약이 없거나 null이면 null을 반환한다. 파서는 그 경우 상세의 명시 Y/N을 읽는다.
String? nativeSupplementCompletionFromEnvelope(Map<String, dynamic>? envelope) {
  if (envelope?['source_api'] != safepeopleSourceApi) return null;
  final native = envelope?['native'];
  final detail = native is Map ? native['detail'] : null;
  final summary = detail is Map ? detail['singoList'] : null;
  if (summary is! Map) return null;
  final history = detail['splmntList'];
  if (history is List && history.isEmpty) {
    if (!['', '0'].contains(_text(summary['splmntDmndNo']))) {
      _fail('native_missing_supplement_history');
    }
    return null;
  }
  final complete = summary['splmntCmptnYn'];
  final supplement = native is Map ? native['supplement'] : null;
  final detailComplete = supplement is Map
      ? supplement['SPLMNT_CMPTN_YN']
      : null;
  if (!['Y', 'N', null].contains(detailComplete)) {
    _fail('native_supplement_status_unverified');
  }
  if (complete != null &&
      detailComplete != null &&
      detailComplete != complete) {
    _fail('native_snapshot_changed');
  }
  if (complete == null) return null;
  if (complete != 'Y' && complete != 'N') {
    _fail('native_supplement_status_unverified');
  }
  final result = envelope?['result'];
  final id = result is Map ? _text(result['C_NO']) : '';
  if (id.isEmpty || _text(summary['cNo']) != id) {
    _fail('native_report_mismatch');
  }
  if (history is! List) _fail('native_missing_supplements');
  final rounds = <int, Map>{};
  for (final row in history) {
    if (row is! Map) _fail('native_invalid_supplement_round');
    final number = int.tryParse(_text(row['splmntDmndNo']));
    if (number == null || number < 1 || rounds.containsKey(number)) {
      _fail('native_invalid_supplement_round');
    }
    rounds[number] = row;
  }
  final latest = rounds[(rounds.keys.toList()..sort()).last]!;
  final latestNo = _text(latest['splmntDmndNo']);
  if (supplement is! Map || _text(supplement['C_NO']) != id) {
    _fail('native_missing_supplement_detail');
  }
  // normalizeNativeDetail의 기존 차수 대조와 동일하다(요약 번호의 누락/빈값 허용도 유지).
  if ((summary['splmntDmndNo'] != null &&
          !['', latestNo].contains(_text(summary['splmntDmndNo']))) ||
      _text(supplement['SPLMNT_DMND_NO']) != latestNo ||
      (result is Map && _text(result['SPLMNT_DMND_NO']) != latestNo)) {
    _fail('native_snapshot_changed');
  }
  return complete as String;
}

/// 저장용 envelope는 바꾸지 않고, 앱용 보완 이력의 파일만 파서에 따로 건넨다.
/// 모든 회차를 차수 순서로 읽으며 완료 여부는 파일 표시 조건이 아니다.
List<Map<String, dynamic>> supplementAttachmentFiles(
  Map<String, dynamic>? envelope,
) {
  if (envelope == null || envelope['source_api'] != safepeopleSourceApi) {
    return const [];
  }
  final native = envelope['native'];
  final detail = native is Map ? native['detail'] : null;
  final report = detail is Map ? detail['singoList'] : null;
  final result = envelope['result'];
  if (report is! Map ||
      result is! Map ||
      _text(report['cNo']) != _text(result['C_NO'])) {
    _fail('native_report_mismatch');
  }
  final history = detail['splmntList'];
  if (history is! List) _fail('native_missing_supplements');
  final rounds = <int, Map>{};
  for (final row in history) {
    if (row is! Map) _fail('native_invalid_supplement_round');
    final number = int.tryParse(_text(row['splmntDmndNo']));
    if (number == null || number < 1 || rounds.containsKey(number)) {
      _fail('native_invalid_supplement_round');
    }
    rounds[number] = row;
  }
  final files = <Map<String, dynamic>>[];
  for (final number in rounds.keys.toList()..sort()) {
    final row = rounds[number]!;
    final names = row['splmntCFilesArr'], urls = row['splmntUrlRfilesArr'];
    if (names == null && urls == null) continue;
    // 첨부가 없는 회차: 공식 앱용 응답은 이름 배열 키를 빼고 주소를 빈 배열로 준다
    // (2026-11-17 S20 실측 42회차: 이름 배열·이름 문자열 3개 모두 없음, 주소 []).
    // 이름이 어디에도 없을 때만 첨부 없음이다. 이름 문자열이 남아 있는데 배열이 없거나,
    // 주소가 있는데 이름이 없으면 아래에서 그대로 불일치로 거절한다.
    if (names == null &&
        urls is List &&
        urls.isEmpty &&
        _text(row['splmntCFiles']).isEmpty &&
        _text(row['splmntCFilesView']).isEmpty &&
        _text(row['splmntCRFiles']).isEmpty) {
      continue;
    }
    if (names is! List || urls is! List) _fail('native_attachment_mismatch');
    // 보존 기간이 지난 파일은 이름만 남아 있어도 주소가 없으면 표시하지 않는다.
    if (urls.isEmpty) continue;
    final indices = nativeAttachmentIndices(names, urls);
    for (var i = 0; i < names.length; i++) {
      files.add({
        'FILE_URL': _fileUrl(urls[indices[i]]),
        'ORGINL_FILE_NM': _text(names[i]),
      });
    }
  }
  return files;
}

Map<String, dynamic> normalizeNativeDetail({
  required String reportId,
  required Map<String, dynamic> detail,
  required Map<String, dynamic> vehicle,
  Map<String, dynamic>? supplement,
  Map<String, dynamic>? previous,
  Map<String, String> searchedCodes = const {},
  Map<String, String> learnedCodes = const {},
}) {
  final report = detail['singoList'];
  if (report is! Map) _fail('native_missing_report');
  if (_text(report['cNo']) != reportId || _text(vehicle['C_NO']) != reportId) {
    _fail('native_report_mismatch');
  }
  previous = nativeEvidenceForReport(reportId, previous);
  if (![
        'cATitle',
        'cAContents',
        'cNow',
        'cDate',
        'sttemntNo',
        'cScore',
        'ssnpcCd',
        'ssnpcType',
        'cFilesArr',
        'urlRfilesArr',
      ].every(report.containsKey) ||
      ![
        'C_NOW',
        'C_A_W',
        'C_A_E',
        'VHRNO',
        'RN_ADRES',
        'C_A_ADD2',
        'STTEMNT_IMAGE_URL',
      ].every(vehicle.containsKey)) {
    _fail('native_incomplete_report');
  }
  if (_text(report['cNow']) != _text(vehicle['C_NOW'])) {
    _fail('native_snapshot_changed');
  }
  final codeSources = <String>[];
  final answers = _answers(
    detail,
    previous,
    searchedCodes: searchedCodes,
    learnedCodes: learnedCodes,
    sources: codeSources,
  );
  final result = Map<String, dynamic>.from(vehicle);
  const fields = {
    'cNo': 'C_NO',
    'cATitle': 'C_A_TITLE',
    'cAContents': 'C_A_CONTENTS',
    'cNow': 'C_NOW',
    'sttemntNo': 'STTEMNT_NO',
    'cScore': 'STSFDG_SCORE',
    'ssnpcCd': 'SSNPC_CD',
    'ssnpcType': 'SSNPC_TYPE',
  };
  for (final entry in fields.entries) {
    result[entry.value] = ['cATitle', 'cAContents'].contains(entry.key)
        ? _reportText(report[entry.key])
        : appText(report[entry.key]);
  }
  result['C_DATE'] = _date(report['cDate']);
  final originalMap = _text(vehicle['STTEMNT_IMAGE_URL']);
  result['STTEMNT_IMAGE_URL'] = originalMap.isEmpty ? '' : _mapUrl(originalMap);
  result['STTEMNT_IMAGE_URL_ORG'] = originalMap;
  result['answers'] = answers;
  final names = report['cFilesArr'], urls = report['urlRfilesArr'];
  if (names is! List || urls is! List) _fail('native_attachment_mismatch');
  // 공식 서버는 지워진(보존 기간이 지난) 첨부의 이름만 남기고 주소 목록은 비워서 준다. 포털 원문도 같은 신고에
  // 첨부 0개다(2026-10-25 실측 10건, 2024~2025년 신고). 주소가 하나도 없으면 첨부 없음으로 본다.
  // 주소가 일부만 빠진 경우는 예전처럼 포털로 보강한다.
  final present = urls.isEmpty ? const [] : names;
  if (present.length != urls.length) _fail('native_attachment_mismatch');
  final indices = nativeAttachmentIndices(present, urls);
  result['ARR_C_FILES'] = [
    for (var i = 0; i < present.length; i++)
      {
        'FILE_URL': _fileUrl(urls[indices[i]]),
        'ORGINL_FILE_NM': _text(present[i]),
      },
  ];
  final history = detail['splmntList'];
  if (history is! List) _fail('native_missing_supplements');
  if (history.isNotEmpty) {
    if (supplement == null || _text(supplement['C_NO']) != reportId) {
      _fail('native_missing_supplement_detail');
    }
    if (![
      'SPLMNT_CMPTN_YN',
      'SPLMNT_DMND_CONTENTS',
      'SPLMNT_ANS_CONTENTS',
      'SPLMNT_VHRNO',
      'SPLMNT_RN_ADRES',
      'SPLMNT_C_A_ADD2',
      'SPLMNT_C_A_W',
      'SPLMNT_C_A_E',
      'SPLMNT_DEVEL_DATE',
      'SPLMNT_DEVEL_TIME',
      'SPLMNT_C_FILES',
      'SPLMNT_C_R_FILES',
    ].every(supplement.containsKey)) {
      _fail('native_incomplete_supplement_detail');
    }
    final rounds = <int, Map>{};
    for (final h in history) {
      if (h is! Map) _fail('native_invalid_supplement_round');
      final number = int.tryParse(_text(h['splmntDmndNo']));
      if (number == null || number < 1 || rounds.containsKey(number)) {
        _fail('native_invalid_supplement_round');
      }
      rounds[number] = h;
    }
    final latest = rounds[(rounds.keys.toList()..sort()).last]!;
    if (report['splmntDmndNo'] != null &&
        ![
          '',
          _text(latest['splmntDmndNo']),
        ].contains(_text(report['splmntDmndNo']))) {
      _fail('native_snapshot_changed');
    }
    if (_text(supplement['SPLMNT_DMND_NO']) != _text(latest['splmntDmndNo'])) {
      _fail('native_snapshot_changed');
    }
    final complete = supplement['SPLMNT_CMPTN_YN'];
    // 공식 서버는 답변까지 난 신고의 보완 상세에서 이 값을 null 로 주기도 한다(2026-10-25 실측 10건, 포털 원문도 같은 null).
    // 보완 기한 종료 여부(포털 SPLMNT_FNSH_YN)는 앱용 응답에 없다. 2026-10-25 사용자 결정: 그 하나 때문에 포털로 가지 않는다 —
    // 답변 없이 보완이 안 끝난 신고는 기한과 관계없이 '보완요청'으로 본다(커뮤니티 지도는 완료 신고만 받으므로 영향 없음).
    if (!['Y', 'N', null].contains(complete)) {
      _fail('native_supplement_status_unverified');
    }
    if (!['splmntDmndDt', 'splmntCmptnDt'].every(latest.containsKey) ||
        _text(latest['splmntDmndDt']).isEmpty ||
        (complete == 'Y' && _text(latest['splmntCmptnDt']).isEmpty)) {
      _fail('native_incomplete_supplement_history');
    }
    if (complete != null && report['splmntCmptnYn'] != complete) {
      _fail('native_snapshot_changed');
    }
    result.addAll({
      for (final entry in supplement.entries)
        if (entry.key.startsWith('SPLMNT_')) entry.key: entry.value,
    });
    const extra = {
      'splmntRqstr': 'SPLMNT_RQSTR',
      'splmntRqstrTelno': 'SPLMNT_RQSTR_TELNO',
      'splmntFnshDt': 'SPLMNT_FNSH_DT',
    };
    for (final entry in extra.entries) {
      if (!latest.containsKey(entry.key)) {
        _fail('native_incomplete_supplement_history');
      }
      result[entry.value] = latest[entry.key];
    }
    result['SPLMNT_DMND_DT'] = _date(latest['splmntDmndDt'], epoch: true);
    result['SPLMNT_CMPTN_DT'] = _date(latest['splmntCmptnDt'], epoch: true);
    result['SPLMNT_FNSH_YN'] = null;
  } else if (!['', '0'].contains(_text(report['splmntDmndNo']))) {
    _fail('native_missing_supplement_history');
  }
  final envelope = <String, dynamic>{
    'source_api': safepeopleSourceApi,
    'result': sanitizeNative(result),
    'native': sanitizeNative({
      'detail': detail,
      'vehicle': vehicle,
      'supplement': supplement,
    }),
    'compatibility': {
      'date_precision': 'minute',
      'agency_code_policy': 'native_or_stored_answer_or_instt_search',
      'agency_code_sources': codeSources,
    },
  };
  late int size;
  try {
    size = utf8.encode(jsonEncode(envelope)).length;
  } catch (_) {
    _fail('native_raw_invalid');
  }
  if (size > 1048576) _fail('native_raw_envelope_too_large');
  return envelope;
}
