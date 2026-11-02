/// 지도와 목록이 공유하는 원좌표 키. 반올림·문자열 변환 없이 저장값을 쓴다.
typedef ReportCoordinates = ({double latitude, double longitude});

ReportCoordinates? reportCoordinates(Object? latitude, Object? longitude) {
  if (latitude is! num ||
      longitude is! num ||
      !latitude.isFinite ||
      !longitude.isFinite ||
      latitude < -90 ||
      latitude > 90 ||
      longitude < -180 ||
      longitude > 180) {
    return null;
  }
  return (latitude: latitude.toDouble(), longitude: longitude.toDouble());
}

/// 지도 집계와 목록 쿼리의 유효 좌표 조건. 원래 저장 열을 그대로 비교한다.
String validReportCoordinatesSql(String latitude, String longitude) =>
    "typeof($latitude) IN ('integer','real') AND "
    "typeof($longitude) IN ('integer','real') AND "
    '$latitude BETWEEN -90 AND 90 AND $longitude BETWEEN -180 AND 180';
