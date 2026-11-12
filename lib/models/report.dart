import '../services/agency_registry.dart';

/// JSON 값을 int?로 안전하게 변환.
/// 서버는 NaN을 빈 문자열('')로 직렬화할 수 있어 `as num?` 직접 캐스팅이 실패함.
int? _toIntOrNull(dynamic v) {
  if (v == null) return null;
  if (v is num) return v.toInt();
  if (v is String) {
    if (v.trim().isEmpty) return null;
    return int.tryParse(v) ?? double.tryParse(v)?.toInt();
  }
  return null;
}

String? _nonEmptyText(dynamic value) {
  final text = value?.toString().trim();
  return (text == null || text.isEmpty) ? null : text;
}

double? _toCoordinateOrNull(dynamic value) {
  final parsed = value is num
      ? value.toDouble()
      : double.tryParse(value?.toString().trim() ?? '');
  return parsed != null && parsed.isFinite ? parsed : null;
}

class Report {
  final String id;
  final String reportNumber;
  final String name;
  final String date;
  final String responseDate;
  final String agency;
  final String? agencyCode; // 원문 기관코드(C_MANAGE_ORG, TEXT·선행 0 보존, 없으면 null)
  final String manager;
  final String status; // 처리상태
  final String result; // 상태 (원본 진행상황)
  final String fineInfo;
  final String penaltyPoints;
  final String carNumber;
  final String?
  ssnpcCd; // 분류용 원시 코드(SSNPC_CD, 정규화만 함 — 분류는 report_category 가 한다). 없으면 null
  final String? ssnpcType; // 분류용 원시 소분류(SSNPC_TYPE, 두 자리). 없으면 null
  final String
  entryValue; // 접수 메뉴-소분류 원문(fine_estimate 분류 보조, SSNPC 코드가 없을 때 fallback)
  final String?
  photoFirstCapture; // 사진_첫촬영(fine_estimate 밤샘주차·2시간 가중 판정용). 없으면 null
  final String? photoLastCapture; // 사진_끝촬영
  final String law;
  final String location;
  final double? latitude;
  final double? longitude;
  final String occurrenceDate;
  final String occurrenceTime;
  final String reportContent;
  final String processContent;
  final String attachedPhotos;
  final String attachedFiles;
  final String supplementPhotos;
  final String supplementFiles;
  final String mapImage;
  final String pollStatus; // 만족도조사여부
  final String processingFinish; // 종결여부 (Y/N)
  final int? rating; // 별점 (1~5, null=미부여)
  final String ratingCause; // 별점사유 (불만족 텍스트, 없으면 '')
  final int totalCount;
  final int validCount;
  final String
  category; // 'traffic' | 'parking' | 'safety' | 'living' | 'other' | '' (서버 응답에서 카테고리를 모를 때 빈 값, 2026-10-11 5분류)
  final int? syncedAt; // 마지막 실제 반영 시각 (epoch millis)
  final int supplementCount; // 누적 보완요청 횟수 (없으면 0)
  final bool supplementCountKnown;
  final bool supplementOpen; // 마지막 round 가 아직 미응답인지 (Y → true)
  final String supplementRequester; // 마지막 round 보완 요청자
  final String supplementRequestedAt; // 마지막 round 보완 요청 일시
  final String supplementCompletedAt; // 마지막 round 보완 완료 일시
  final String supplementRequest; // 마지막 round 요청 내용
  final String supplementOpinion; // 마지막 round 의 신고자 보완 의견

  /// false 면 목록용 열만 읽은 신고다(SQ-P06): 신고내용·처리내용·첨부·지도·보완 내용이 비어 있다.
  /// 상세 시트는 열 때 한 건을 다시 읽는다. 이런 신고를 DB 에 다시 쓰지 않는다.
  final bool detailLoaded;

  /// [reportToMap] 등 JSON 보관 때 [detailLoaded] false 를 남기는 키(보관된 별점 결과에서 상세를 열 때 다시 읽게).
  static const detailOmittedKey = '_detail_omitted';

  Report({
    required this.id,
    required this.reportNumber,
    required this.name,
    required this.date,
    required this.responseDate,
    required this.agency,
    this.agencyCode,
    required this.manager,
    required this.status,
    required this.result,
    required this.fineInfo,
    required this.penaltyPoints,
    required this.carNumber,
    this.ssnpcCd,
    this.ssnpcType,
    this.entryValue = '',
    this.photoFirstCapture,
    this.photoLastCapture,
    required this.law,
    required this.location,
    this.latitude,
    this.longitude,
    required this.occurrenceDate,
    required this.occurrenceTime,
    required this.reportContent,
    required this.processContent,
    this.attachedPhotos = '',
    this.attachedFiles = '',
    this.supplementPhotos = '',
    this.supplementFiles = '',
    this.mapImage = '',
    this.pollStatus = '답변 대기',
    this.processingFinish = 'N',
    this.rating,
    this.ratingCause = '',
    this.totalCount = 0,
    this.validCount = 0,
    this.category = '',
    this.syncedAt,
    this.supplementCount = 0,
    this.supplementCountKnown = true,
    this.supplementOpen = false,
    this.supplementRequester = '',
    this.supplementRequestedAt = '',
    this.supplementCompletedAt = '',
    this.supplementRequest = '',
    this.supplementOpinion = '',
    this.detailLoaded = true,
  });

  /// 필드를 하나도 빠뜨리지 않고 복사한다(손으로 복사하다 새 필드를 놓쳐 저장 때 지워지던 문제 — 저장 계층 재설계 M-22).
  /// nullable 필드를 null 로 바꾸려면 [clearRating] 처럼 명시한다.
  Report copyWith({
    String? id,
    String? reportNumber,
    String? name,
    String? date,
    String? responseDate,
    String? agency,
    String? agencyCode,
    String? manager,
    String? status,
    String? result,
    String? fineInfo,
    String? penaltyPoints,
    String? carNumber,
    String? ssnpcCd,
    String? ssnpcType,
    String? entryValue,
    String? photoFirstCapture,
    String? photoLastCapture,
    String? law,
    String? location,
    double? latitude,
    double? longitude,
    String? occurrenceDate,
    String? occurrenceTime,
    String? reportContent,
    String? processContent,
    String? attachedPhotos,
    String? attachedFiles,
    String? supplementPhotos,
    String? supplementFiles,
    String? mapImage,
    String? pollStatus,
    String? processingFinish,
    int? rating,
    String? ratingCause,
    int? totalCount,
    int? validCount,
    String? category,
    int? syncedAt,
    int? supplementCount,
    bool? supplementCountKnown,
    bool? supplementOpen,
    String? supplementRequester,
    String? supplementRequestedAt,
    String? supplementCompletedAt,
    String? supplementRequest,
    String? supplementOpinion,
    bool? detailLoaded,
    bool clearRating = false,
    bool clearAgencyCode = false,
  }) {
    return Report(
      id: id ?? this.id,
      reportNumber: reportNumber ?? this.reportNumber,
      name: name ?? this.name,
      date: date ?? this.date,
      responseDate: responseDate ?? this.responseDate,
      agency: agency ?? this.agency,
      agencyCode: clearAgencyCode ? null : (agencyCode ?? this.agencyCode),
      manager: manager ?? this.manager,
      status: status ?? this.status,
      result: result ?? this.result,
      fineInfo: fineInfo ?? this.fineInfo,
      penaltyPoints: penaltyPoints ?? this.penaltyPoints,
      carNumber: carNumber ?? this.carNumber,
      ssnpcCd: ssnpcCd ?? this.ssnpcCd,
      ssnpcType: ssnpcType ?? this.ssnpcType,
      entryValue: entryValue ?? this.entryValue,
      photoFirstCapture: photoFirstCapture ?? this.photoFirstCapture,
      photoLastCapture: photoLastCapture ?? this.photoLastCapture,
      law: law ?? this.law,
      location: location ?? this.location,
      latitude: latitude ?? this.latitude,
      longitude: longitude ?? this.longitude,
      occurrenceDate: occurrenceDate ?? this.occurrenceDate,
      occurrenceTime: occurrenceTime ?? this.occurrenceTime,
      reportContent: reportContent ?? this.reportContent,
      processContent: processContent ?? this.processContent,
      attachedPhotos: attachedPhotos ?? this.attachedPhotos,
      attachedFiles: attachedFiles ?? this.attachedFiles,
      supplementPhotos: supplementPhotos ?? this.supplementPhotos,
      supplementFiles: supplementFiles ?? this.supplementFiles,
      mapImage: mapImage ?? this.mapImage,
      pollStatus: pollStatus ?? this.pollStatus,
      processingFinish: processingFinish ?? this.processingFinish,
      rating: clearRating ? null : (rating ?? this.rating),
      ratingCause: ratingCause ?? this.ratingCause,
      totalCount: totalCount ?? this.totalCount,
      validCount: validCount ?? this.validCount,
      category: category ?? this.category,
      syncedAt: syncedAt ?? this.syncedAt,
      supplementCount: supplementCount ?? this.supplementCount,
      supplementCountKnown:
          supplementCountKnown ??
          (supplementCount != null ? true : this.supplementCountKnown),
      supplementOpen: supplementOpen ?? this.supplementOpen,
      supplementRequester: supplementRequester ?? this.supplementRequester,
      supplementRequestedAt:
          supplementRequestedAt ?? this.supplementRequestedAt,
      supplementCompletedAt:
          supplementCompletedAt ?? this.supplementCompletedAt,
      supplementRequest: supplementRequest ?? this.supplementRequest,
      supplementOpinion: supplementOpinion ?? this.supplementOpinion,
      detailLoaded: detailLoaded ?? this.detailLoaded,
    );
  }

  String get statusWithFine {
    final statusText = status.trim();
    final fineText = fineInfo.trim();
    if (statusText.isEmpty) return fineText;
    if (fineText.isEmpty) return statusText;
    return '$statusText · $fineText';
  }

  factory Report.fromJson(Map<String, dynamic> json) {
    return Report(
      id: json['ID']?.toString() ?? '',
      reportNumber: json['신고번호']?.toString() ?? '',
      name: json['신고명']?.toString() ?? '',
      date: json['신고일']?.toString() ?? '',
      responseDate: json['답변일']?.toString() ?? '',
      agency:
          AgencyRegistry.displayCurrentAgencyOrNull(
            json['처리기관코드']?.toString(),
            json['처리기관']?.toString(),
          ) ??
          // registry 로 못 풀면 PC 서버가 함께 보낸 현행 표시명(하위호환 추가 필드, 2026-10-18), 없으면 원문.
          _nonEmptyText(json['agency_name_current']) ??
          json['처리기관']?.toString() ??
          '',
      // NULL 보존: DB NULL 을 '' 로 바꾸면 다시 저장할 때 '' 가 된다(REVIEW2 중간-3).
      agencyCode: json['처리기관코드']?.toString(),
      manager: json['담당자']?.toString() ?? '',
      status: (json['처리상태'] ?? json['상태'])?.toString() ?? '',
      result: (json['상태'] ?? json['결과'])?.toString() ?? '',
      fineInfo: json['범칙금_과태료']?.toString() ?? '',
      penaltyPoints: json['벌점']?.toString() ?? '',
      carNumber: json['차량번호']?.toString() ?? '',
      ssnpcCd: json['ssnpc_cd']?.toString(),
      ssnpcType: json['ssnpc_type']?.toString(),
      entryValue: json['entry_value']?.toString() ?? '',
      photoFirstCapture: json['사진_첫촬영']?.toString(),
      photoLastCapture: json['사진_끝촬영']?.toString(),
      law: json['위반법규']?.toString() ?? '',
      location: json['위반장소']?.toString() ?? '',
      latitude: _toCoordinateOrNull(json['위도']),
      longitude: _toCoordinateOrNull(json['경도']),
      occurrenceDate: json['발생일자']?.toString() ?? '',
      occurrenceTime: json['발생시각']?.toString() ?? '',
      reportContent: json['신고내용']?.toString() ?? '',
      processContent: json['처리내용']?.toString() ?? '',
      attachedPhotos: json['첨부사진']?.toString() ?? '',
      attachedFiles: json['첨부파일']?.toString() ?? '',
      supplementPhotos: json['보완_첨부사진']?.toString() ?? '',
      supplementFiles: json['보완_첨부파일']?.toString() ?? '',
      mapImage: json['지도']?.toString() ?? '',
      pollStatus: json['만족도조사여부']?.toString() ?? '답변 대기',
      processingFinish: json['종결여부']?.toString() ?? 'N',
      rating: _toIntOrNull(json['별점']),
      ratingCause: json['별점사유']?.toString() ?? '',
      totalCount: _toIntOrNull(json['total_count']) ?? 0,
      validCount: _toIntOrNull(json['valid_count']) ?? 0,
      category: json['category']?.toString() ?? '',
      syncedAt: _toIntOrNull(json['synced_at']),
      supplementCount: _toIntOrNull(json['보완횟수']) ?? 0,
      supplementCountKnown: _toIntOrNull(json['보완횟수']) != null,
      supplementOpen: (json['보완_미응답']?.toString() ?? 'N') == 'Y',
      supplementRequester: json['보완_요청자']?.toString() ?? '',
      supplementRequestedAt: json['보완_요청일시']?.toString() ?? '',
      supplementCompletedAt: json['보완_완료일시']?.toString() ?? '',
      supplementRequest: json['보완_요청_내용']?.toString() ?? '',
      supplementOpinion: json['보완_신고자_의견']?.toString() ?? '',
      detailLoaded: json[detailOmittedKey] != true,
    );
  }
}

class DashboardStats {
  final String lastCrawlTime;
  final int total;
  final int acceptCount;
  final int partialCount;
  final int rejectCount;
  final int supplementCount;
  final int processingCount;
  final int completedCount;
  final int withdrawCount;
  final int withdrawRawCount;
  final int withdrawGraphCount;
  final int tFineCount;
  final int tPenaltyCount;
  final int tRejectCount;
  final int tUnconfirmedCount;
  final List<Report> recentAnswers;
  final List<Report> watchlist;
  final int? watchlistTotal;
  final bool? excludeWithdraw;

  DashboardStats({
    required this.lastCrawlTime,
    required this.total,
    required this.acceptCount,
    required this.partialCount,
    required this.rejectCount,
    required this.supplementCount,
    required this.processingCount,
    required this.completedCount,
    required this.withdrawCount,
    required this.withdrawRawCount,
    required this.withdrawGraphCount,
    required this.tFineCount,
    required this.tPenaltyCount,
    required this.tRejectCount,
    required this.tUnconfirmedCount,
    required this.recentAnswers,
    required this.watchlist,
    this.watchlistTotal,
    this.excludeWithdraw,
  });

  DashboardStats copyWith({
    String? lastCrawlTime,
    int? total,
    int? acceptCount,
    int? partialCount,
    int? rejectCount,
    int? supplementCount,
    int? processingCount,
    int? completedCount,
    int? withdrawCount,
    int? withdrawRawCount,
    int? withdrawGraphCount,
    int? tFineCount,
    int? tPenaltyCount,
    int? tRejectCount,
    int? tUnconfirmedCount,
    List<Report>? recentAnswers,
    List<Report>? watchlist,
    int? watchlistTotal,
    bool? excludeWithdraw,
  }) {
    return DashboardStats(
      lastCrawlTime: lastCrawlTime ?? this.lastCrawlTime,
      total: total ?? this.total,
      acceptCount: acceptCount ?? this.acceptCount,
      partialCount: partialCount ?? this.partialCount,
      rejectCount: rejectCount ?? this.rejectCount,
      supplementCount: supplementCount ?? this.supplementCount,
      processingCount: processingCount ?? this.processingCount,
      completedCount: completedCount ?? this.completedCount,
      withdrawCount: withdrawCount ?? this.withdrawCount,
      withdrawRawCount: withdrawRawCount ?? this.withdrawRawCount,
      withdrawGraphCount: withdrawGraphCount ?? this.withdrawGraphCount,
      tFineCount: tFineCount ?? this.tFineCount,
      tPenaltyCount: tPenaltyCount ?? this.tPenaltyCount,
      tRejectCount: tRejectCount ?? this.tRejectCount,
      tUnconfirmedCount: tUnconfirmedCount ?? this.tUnconfirmedCount,
      recentAnswers: recentAnswers ?? this.recentAnswers,
      watchlist: watchlist ?? this.watchlist,
      watchlistTotal: watchlistTotal ?? this.watchlistTotal,
      excludeWithdraw: excludeWithdraw ?? this.excludeWithdraw,
    );
  }

  factory DashboardStats.fromJson(Map<String, dynamic> json) {
    var recentList = json['recent_answers'] as List? ?? [];
    var watchList = json['watchlist'] as List? ?? [];
    final excludeWithdraw = json.containsKey('exclude_withdraw')
        ? json['exclude_withdraw'] as bool?
        : null;
    final rawWithdrawCount =
        _toIntOrNull(json['withdrawRawCount']) ??
        _toIntOrNull(json['withdrawCount']) ??
        0;
    final serverWithdrawCount = _toIntOrNull(json['withdrawCount']) ?? 0;
    final graphWithdrawCount =
        _toIntOrNull(json['withdrawGraphCount']) ??
        (excludeWithdraw == true ? serverWithdrawCount : rawWithdrawCount);

    return DashboardStats(
      lastCrawlTime: json['last_crawl_time']?.toString() ?? '',
      total: _toIntOrNull(json['total']) ?? 0,
      acceptCount: _toIntOrNull(json['acceptCount']) ?? 0,
      partialCount: _toIntOrNull(json['partialCount']) ?? 0,
      rejectCount: _toIntOrNull(json['rejectCount']) ?? 0,
      supplementCount: _toIntOrNull(json['supplementCount']) ?? 0,
      processingCount: _toIntOrNull(json['processingCount']) ?? 0,
      completedCount: _toIntOrNull(json['completedCount']) ?? 0,
      withdrawCount: rawWithdrawCount,
      withdrawRawCount: rawWithdrawCount,
      withdrawGraphCount: graphWithdrawCount,
      tFineCount: _toIntOrNull(json['tFineCount']) ?? 0,
      tPenaltyCount: _toIntOrNull(json['tPenaltyCount']) ?? 0,
      tRejectCount: _toIntOrNull(json['tRejectCount']) ?? 0,
      tUnconfirmedCount: _toIntOrNull(json['tUnconfirmedCount']) ?? 0,
      recentAnswers: recentList
          .map((i) => Report.fromJson(i as Map<String, dynamic>))
          .toList(),
      watchlist: watchList
          .map((i) => Report.fromJson(i as Map<String, dynamic>))
          .toList(),
      watchlistTotal: _toIntOrNull(json['watchlist_total']) ?? watchList.length,
      excludeWithdraw: excludeWithdraw,
    );
  }
}
