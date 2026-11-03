import 'dart:convert';
import 'upload_gate.dart';

const ownershipSummaryMaxBytes = 32768;
const ownershipQueryMaxChars = 7000;

void _closed(
  Map value,
  Set<String> allowed, [
  Set<String> required = const {},
]) {
  if (value.keys.any((k) => k is! String || !allowed.contains(k)) ||
      required.any((k) => !value.containsKey(k))) {
    throw const FormatException('ownership_summary_invalid');
  }
}

DateTime ownershipUtc(Object? value) {
  if (value is! String ||
      !RegExp(
        r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,6})?Z$',
      ).hasMatch(value)) {
    throw const FormatException('ownership_time_invalid');
  }
  final d = DateTime.tryParse(value);
  if (d == null ||
      d.toIso8601String().substring(0, 19) != value.substring(0, 19)) {
    throw const FormatException('ownership_time_invalid');
  }
  return d.toUtc();
}

bool ownershipVersion(Object? value) =>
    value is String &&
    value.length <= 40 &&
    RegExp(
      r'^[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9]+)?$',
    ).hasMatch(value);

final class OwnershipEvidence {
  OwnershipEvidence._(
    this.hint,
    this.day,
    this.sido,
    this.sigungu,
    this.fingerprint,
  );
  final String? hint, day, sido, sigungu, fingerprint;
  factory OwnershipEvidence.parse(Object? raw) {
    if (raw is! Map) throw const FormatException('ownership_summary_invalid');
    _closed(raw, {
      'report_number_hint',
      'report_day',
      'district',
      'content_fingerprint',
    });
    final hint = raw['report_number_hint'],
        day = raw['report_day'],
        fp = raw['content_fingerprint'];
    if (raw.containsKey('report_number_hint') &&
        (hint is! String ||
            !RegExp(r'^SPP-\*{6}-\*{6}[0-9]{2}$').hasMatch(hint))) {
      throw const FormatException('ownership_summary_invalid');
    }
    if (raw.containsKey('report_day')) {
      if (day is! String ||
          !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(day) ||
          DateTime.tryParse(
                '${day}T00:00:00Z',
              )?.toIso8601String().substring(0, 10) !=
              day) {
        throw const FormatException('ownership_summary_invalid');
      }
    }
    if (raw.containsKey('content_fingerprint') &&
        (fp is! String || !RegExp(r'^[0-9a-f]{16}$').hasMatch(fp))) {
      throw const FormatException('ownership_summary_invalid');
    }
    String? sido, sigungu;
    if (raw.containsKey('district')) {
      final d = raw['district'];
      if (d is! Map) throw const FormatException('ownership_summary_invalid');
      _closed(d, {'sido', 'sigungu'}, {'sido', 'sigungu'});
      const provinces = {
        '서울특별시',
        '부산광역시',
        '대구광역시',
        '인천광역시',
        '광주광역시',
        '대전광역시',
        '울산광역시',
        '세종특별자치시',
        '경기도',
        '강원특별자치도',
        '강원도',
        '충청북도',
        '충청남도',
        '전북특별자치도',
        '전라북도',
        '전라남도',
        '경상북도',
        '경상남도',
        '제주특별자치도',
      };
      if (d['sido'] is! String ||
          !provinces.contains(d['sido']) ||
          d['sigungu'] is! String ||
          (d['sigungu'] as String).length > 40 ||
          !RegExp(
            r'^[가-힣]+[시군구]( [가-힣]+구)?$',
          ).hasMatch(d['sigungu'] as String)) {
        throw const FormatException('ownership_summary_invalid');
      }
      sido = d['sido'] as String;
      sigungu = d['sigungu'] as String;
    }
    return OwnershipEvidence._(
      hint as String?,
      day as String?,
      sido,
      sigungu,
      fp as String?,
    );
  }
  Map<String, Object?> toJson({Set<String> omit = const {}}) => {
    if (hint != null && !omit.contains('report_number_hint'))
      'report_number_hint': hint,
    if (day != null && !omit.contains('report_day')) 'report_day': day,
    if (sido != null && !omit.contains('district'))
      'district': {'sido': sido, 'sigungu': sigungu},
    if (fingerprint != null && !omit.contains('content_fingerprint'))
      'content_fingerprint': fingerprint,
  };
}

final class OwnershipSupportSummary {
  OwnershipSupportSummary._(
    this.inquiryId,
    this.appVersion,
    this.blockedAt,
    this.exportedAt,
    this.evidence,
  );
  final String inquiryId, appVersion;
  final DateTime blockedAt, exportedAt;
  final List<OwnershipEvidence> evidence;
  factory OwnershipSupportSummary.parse(Object? raw) {
    if (raw is! Map ||
        utf8.encode(jsonEncode(raw)).length > ownershipSummaryMaxBytes) {
      throw const FormatException('ownership_summary_invalid');
    }
    const keys = {
      'export_schema',
      'inquiry_id',
      'app_version',
      'blocked_at',
      'exported_at',
      'evidence',
    };
    _closed(raw, keys, keys);
    final id = raw['inquiry_id'],
        version = raw['app_version'],
        items = raw['evidence'];
    if (raw['export_schema'] != 1 ||
        id is! String ||
        !AccountUploadControl.inquiryPattern.hasMatch(id) ||
        !ownershipVersion(version) ||
        items is! List ||
        items.length > 3) {
      throw const FormatException('ownership_summary_invalid');
    }
    return OwnershipSupportSummary._(
      id,
      version as String,
      ownershipUtc(raw['blocked_at']),
      ownershipUtc(raw['exported_at']),
      List.unmodifiable(items.map(OwnershipEvidence.parse)),
    );
  }
  factory OwnershipSupportSummary.minimum(
    AccountUploadControl control,
    String version, {
    DateTime? now,
  }) => OwnershipSupportSummary.parse({
    'export_schema': 1,
    'inquiry_id': control.inquiryId,
    'app_version': version,
    'blocked_at': control.blockedAt?.toIso8601String(),
    'exported_at': (now ?? DateTime.now()).toUtc().toIso8601String(),
    'evidence': [],
  });
  Map<String, Object?> toJson() => {
    'export_schema': 1,
    'inquiry_id': inquiryId,
    'app_version': appVersion,
    'blocked_at': blockedAt.toIso8601String(),
    'exported_at': exportedAt.toIso8601String(),
    'evidence': [for (final item in evidence) item.toJson()],
  };
  String get compactJson {
    final result = jsonEncode(toJson());
    if (utf8.encode(result).length > ownershipSummaryMaxBytes) {
      throw const FormatException('ownership_summary_too_large');
    }
    return result;
  }

  OwnershipSupportSummary selected(
    Map<int, Set<String>> omitted, {
    Set<int> excluded = const {},
  }) => OwnershipSupportSummary.parse({
    ...toJson(),
    'evidence': [
      for (var i = 0; i < evidence.length; i++)
        if (!excluded.contains(i))
          evidence[i].toJson(omit: omitted[i] ?? const {}),
    ],
  });
}

final class OwnershipSupportResponse {
  OwnershipSupportResponse._(this.control, this.summary);
  final AccountUploadControl control;
  final OwnershipSupportSummary? summary;
  factory OwnershipSupportResponse.parse(
    Map<String, Object?> response, {
    required String inquiryId,
    required String appVersion,
  }) {
    const keys = {
      'protocol',
      'ownership_block_version',
      'account_upload',
      'summary',
    };
    if (utf8.encode(jsonEncode(response)).length > ownershipSummaryMaxBytes) {
      throw const FormatException('ownership_summary_too_large');
    }
    _closed(response, keys, keys);
    if (response['protocol'] != 3 || response['ownership_block_version'] != 1) {
      throw const FormatException('ownership_summary_invalid');
    }
    final control = AccountUploadControl.parse(response['account_upload']);
    if (!control.blocked) {
      if (response['summary'] != null) {
        throw const FormatException('ownership_summary_invalid');
      }
      return OwnershipSupportResponse._(control, null);
    }
    final summary = OwnershipSupportSummary.parse(response['summary']);
    if (summary.inquiryId != inquiryId ||
        summary.appVersion != appVersion ||
        summary.inquiryId != control.inquiryId ||
        summary.blockedAt != control.blockedAt) {
      throw const FormatException('ownership_summary_conflict');
    }
    return OwnershipSupportResponse._(control, summary);
  }
}

/// D80 measures the actual encoded query value, not UTF-16 JSON length. This
/// helper also covers the 7000/7001 boundary independently of today's smaller DTO.
bool ownershipSummaryFitsQuery(
  String encoded, {
  int budget = ownershipQueryMaxChars,
}) => encoded.length <= budget.clamp(0, ownershipQueryMaxChars);

class OwnershipInquiryLink {
  OwnershipInquiryLink(this.uri, this.fileFallback);
  final Uri uri;
  final bool fileFallback;
  static const fallbackText = '양식의 요약 파일 첨부 칸에 첨부';
  factory OwnershipInquiryLink.fromSummary(
    OwnershipSupportSummary summary, {
    int budget = ownershipQueryMaxChars,
  }) {
    final compact = summary.compactJson;
    final include = ownershipSummaryFitsQuery(
      Uri.encodeQueryComponent(compact),
      budget: budget,
    );
    return OwnershipInquiryLink(
      Uri.https('github.com', '/Fentanest/safetyreport-mobile/issues/new', {
        'template': 'ownership-conflict.yml',
        'inquiry-id': summary.inquiryId,
        'app-version': summary.appVersion,
        if (include) 'masked-summary': compact,
      }),
      !include,
    );
  }
}
