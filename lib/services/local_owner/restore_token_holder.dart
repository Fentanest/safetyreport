/// 서버 복원처럼 한 번의 화면 흐름 안에서만 쓰는 자격을 메모리에만 둔다.
///
/// 디스크·SharedPreferences·FlutterSecureStorage·로그에 쓰지 않는다. 흐름이
/// 끝나거나 취소·예외로 빠져나갈 때 [clear] 로 즉시 덮어쓴다. 한 슬롯은 한
/// 값만 들고 있고 [take] 는 값을 돌려준 뒤 같은 자리에서 지운다.
final class RestoreTokenHolder {
  String? _token;

  bool get isPresent => _token?.isNotEmpty ?? false;

  /// 값이 있을 때만 true. 빈 문자열은 없는 것으로 본다.
  bool put(String? token) {
    final value = token?.trim() ?? '';
    _token = value.isEmpty ? null : value;
    return _token != null;
  }

  /// 값을 꺼내고 같은 자리에서 지운다. 이후 이 홀더는 빈 상태다.
  String? take() {
    final value = _token;
    _token = null;
    return value;
  }

  /// 값을 읽기만 한다(전송 직전 등). 지우지 않는다.
  String? peek() => _token;

  void clear() {
    _token = null;
  }
}
