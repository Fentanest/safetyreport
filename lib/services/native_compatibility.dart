/// 공식 앱용 조회 계약을 만족하지 못한 응답.
class NativeCompatibilityException implements Exception {
  const NativeCompatibilityException(this.code);
  final String code;
  @override
  String toString() => code;
}
