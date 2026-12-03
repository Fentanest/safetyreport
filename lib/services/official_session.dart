import 'dart:convert';
import 'dart:io';

import 'server_error_message.dart';

/// 회원 정보 손상·불일치는 네트워크 장애나 번호 결측으로 낮추지 않는다.
class OfficialMemberInfoException implements Exception, UserFacingError {
  const OfficialMemberInfoException();
  @override
  String get userMessage => '안전신문고 계정 정보를 확인하지 못해 조회를 멈췄어요. 다시 로그인해 주세요.';
  @override
  int? get httpStatus => null;
  @override
  String toString() => userMessage;
}

/// 공식 사이트 토큰과 서버 세션을 한 저장 단위로 묶는다. 로그에 출력하지 않는다.
///
/// 포털 세션은 기본 이름과 보안 접두사가 붙은 변형을 다룬다. 포털 `/oauth/token` 이
/// 토큰을 JSON 본문 대신 `Set-Cookie`로 내리므로
/// 이 이름들도 보관·전송한다. 앱용 세션([allCookies] true)은 공식 앱의 쿠키 저장소처럼
/// 앱용 주소가 준 쿠키를 이름 제한 없이 모두 보관·전송한다(2026-10-24 사용자 결정).
class OfficialSession {
  const OfficialSession({
    required this.token,
    required this.username,
    required this.epoch,
    required this.cookies,
    this.expiresAt,
    this.allCookies = false,
    this.cookieExpiry = const {},
    this.memberPhone,
    bool? memberPhoneChecked,
  }) : memberPhoneChecked = memberPhoneChecked ?? (memberPhone != null);
  final String token;
  final String username;
  final String epoch;
  final int? expiresAt;
  final Map<String, String> cookies;
  final bool allCookies;

  /// 앱용 암호화 세션에만 저장. null=미수집, ''=로그인에서 결측 확인.
  /// 포털 세션·설정 번호와 공유하지 않는다.
  final String? memberPhone;

  /// 로그인 응답을 이 세션에 대해 확인했는지. 확인했는데 번호를 알 수 없으면
  /// [memberPhone]은 null이고 이 값만 true다 — 번호를 쓰는 요청마다 다시 로그인하지 않게 한다.
  final bool memberPhoneChecked;

  static bool _validPhone(String value) =>
      value.isEmpty || RegExp(r'^\+?[0-9]{7,15}$').hasMatch(value);

  /// 계정은 대소문자·공백까지 정확히 일치해야 번호를 채택한다. 값을 보정하지 않는다.
  /// 응답 모양이 다르거나 계정이 다르거나 번호 형식이 맞지 않으면 null(번호를 알 수 없음)이다 —
  /// 로그인 실패가 아니다. 번호가 정말 없으면 ''.
  static String? phoneFromLogin(Map<String, dynamic> body, String username) {
    final rows = body['loginList'];
    if (rows is! List || rows.length != 1 || rows.single is! Map) return null;
    final member = rows.single as Map;
    if (member['cId'] != username) return null;
    final phone = member['cPhone2'];
    if (phone == null) return '';
    if (phone is! String || !_validPhone(phone)) return null;
    return phone;
  }

  /// 쿠키별 만료 시각(epoch ms). `Max-Age`/`Expires`가 없던 쿠키(세션 쿠키)는 없다.
  /// 만료된 쿠키는 보내지 않는다. Path·Domain 은 보존하지 않는다(한 주소에만 보내므로).
  /// 포털 세션도 2026-10-30부터 기록한다 — 리프레시 토큰 쿠키(30분)가 살아 있는지 알아야 한다.
  final Map<String, int> cookieExpiry;

  bool _live(String name) {
    final at = cookieExpiry[name];
    return at == null || at > DateTime.now().millisecondsSinceEpoch;
  }

  /// 값이 있고 만료되지 않은 쿠키인지.
  bool cookieLive(String name) =>
      (cookies[name]?.isNotEmpty ?? false) && _live(name);

  /// 이름 변형 가운데 하나라도 값이 있으면 세션 쿠키가 있다.
  static bool hasSessionCookie(Map<String, String> cookies) =>
      _firstCookieValue(_sessionCookie, cookies) != null;

  /// 값이 있고 만료되지 않은 이름 변형이 있는지.
  bool get sessionCookieLive =>
      _cookieVariants[_sessionCookie]!.any(cookieLive);
  bool get refreshCookieLive =>
      _cookieVariants[_refreshCookie]!.any(cookieLive);

  /// 받은 포털 토큰 쿠키 가운데 가장 우선하는 이름의 값을 읽는다.
  static String? accessTokenFromCookies(Map<String, String> cookies) =>
      _firstCookieValue(_accessCookie, cookies);

  static String? _firstCookieValue(String base, Map<String, String> cookies) {
    for (final name in _cookieVariants[base]!) {
      final value = cookies[name];
      if (value != null && value.isNotEmpty) return value;
    }
    return null;
  }

  bool get ready => token.isNotEmpty && hasSessionCookie(cookies);
  String get cookieHeader => [
    for (final name in allCookies ? cookies.keys : _portalCookieNames)
      if (cookieLive(name)) '$name=${cookies[name]}',
  ].join('; ');

  static const _sessionCookie = 'JSESSIONID';
  static const _accessCookie = 'safepeople.accessToken';
  static const _refreshCookie = 'safepeople.refreshToken';
  static const _prefixes = ['__Host-', '__Secure-', ''];
  // 접두사는 기본 이름에 한 번만 붙인다. 저장·전송·삭제에는 받은 이름을 그대로 쓴다.
  static final _cookieVariants = {
    for (final base in [
      _sessionCookie,
      'WMONID',
      _accessCookie,
      _refreshCookie,
      'safepeople.loginState',
    ])
      base: [for (final prefix in _prefixes) '$prefix$base'],
  };
  static final _portalCookieNames = _cookieVariants.values
      .expand((names) => names)
      .toSet();

  static Map<String, String> mergeCookies(
    Map<String, String> previous,
    Iterable<Cookie> updates, {
    bool allCookies = false,
  }) {
    final result = Map<String, String>.of(previous);
    for (final c in updates) {
      if (!allCookies && !_portalCookieNames.contains(c.name)) continue;
      if (c.value.isEmpty ||
          (c.maxAge != null && c.maxAge! <= 0) ||
          (c.maxAge == null &&
              c.expires != null &&
              !c.expires!.isAfter(DateTime.now()))) {
        result.remove(c.name);
      } else {
        result[c.name] = c.value;
      }
    }
    return result;
  }

  /// [mergeCookies] 와 짝을 이루는 포털 쿠키 만료 시각 갱신. 만료 속성이 없는 쿠키는 기록을 지우고,
  /// 병합 결과 [cookies] 에 없는 이름도 뺀다.
  static Map<String, int> mergeExpiry(
    Map<String, int> previous,
    Iterable<Cookie> updates,
    Map<String, String> cookies,
  ) {
    final now = DateTime.now();
    final result = Map<String, int>.of(previous);
    for (final c in updates) {
      final at = c.maxAge != null
          ? now.add(Duration(seconds: c.maxAge!))
          : c.expires;
      if (at == null) {
        result.remove(c.name);
      } else {
        result[c.name] = at.millisecondsSinceEpoch;
      }
    }
    result.removeWhere((name, _) => !cookies.containsKey(name));
    return result;
  }

  /// 앱용 세션 쿠키 병합: 값과 만료 시각을 함께 갱신하고, 삭제·이미 만료된 쿠키는 둘 다에서 뺀다.
  static ({Map<String, String> cookies, Map<String, int> expiry})
  mergeNativeCookies(
    Map<String, String> previous,
    Map<String, int> previousExpiry,
    Iterable<Cookie> updates,
  ) {
    final now = DateTime.now();
    final cookies = Map<String, String>.of(previous);
    final expiry = Map<String, int>.of(previousExpiry);
    for (final c in updates) {
      final at = c.maxAge != null
          ? now.add(Duration(seconds: c.maxAge!))
          : c.expires;
      if (c.value.isEmpty || (at != null && !at.isAfter(now))) {
        cookies.remove(c.name);
        expiry.remove(c.name);
      } else {
        cookies[c.name] = c.value;
        if (at == null) {
          expiry.remove(c.name);
        } else {
          expiry[c.name] = at.millisecondsSinceEpoch;
        }
      }
    }
    final nowMs = now.millisecondsSinceEpoch;
    for (final name in expiry.keys.toList()) {
      if (expiry[name]! <= nowMs) {
        expiry.remove(name);
        cookies.remove(name);
      }
    }
    return (cookies: cookies, expiry: expiry);
  }

  static Iterable<Cookie> parseSetCookie(String? raw) sync* {
    if (raw == null) return;
    // package:http 는 여러 Set-Cookie를 합친다. Expires의 날짜 쉼표는 분리하지 않는다.
    for (final part in raw.split(
      RegExp(r',(?=\s*[A-Za-z0-9_!#$%&*+.^`|~-]+=)'),
    )) {
      try {
        yield Cookie.fromSetCookieValue(part.trim());
      } on FormatException {
        /* 잘못된 쿠키는 사용하지 않는다. */
      }
    }
  }

  String encode() => jsonEncode({
    'token': token,
    'username': username,
    'epoch': epoch,
    'expires_at': expiresAt,
    'cookies': cookies,
    if (allCookies && memberPhone != null) 'member_phone': memberPhone,
    if (allCookies && memberPhoneChecked) 'member_checked': true,
    if (cookieExpiry.isNotEmpty) 'cookie_expiry': cookieExpiry,
  });
  static OfficialSession? decode(
    String? raw, {
    bool allCookies = false,
    bool strictMember = true,
  }) {
    try {
      final m = jsonDecode(raw!) as Map;
      final cookies = (m['cookies'] as Map).cast<String, String>();
      var corrupt = false;
      var phone = allCookies ? m['member_phone'] : null;
      if (allCookies &&
          m.containsKey('member_phone') &&
          (phone is! String || !_validPhone(phone))) {
        // 손상된 번호는 iOS에서만 오류다. Android는 번호 저장 전과 같게 번호만 모르는 것으로 본다.
        if (strictMember) throw const OfficialMemberInfoException();
        phone = null;
        corrupt = true;
      }
      return OfficialSession(
        token: m['token'] as String,
        username: m['username'] as String,
        epoch: m['epoch'] as String,
        expiresAt: m['expires_at'] as int?,
        allCookies: allCookies,
        memberPhone: phone as String?,
        memberPhoneChecked:
            allCookies &&
            !corrupt &&
            (m['member_checked'] == true || phone != null),
        cookieExpiry: m['cookie_expiry'] is Map
            ? {
                for (final e in (m['cookie_expiry'] as Map).entries)
                  if (allCookies || _portalCookieNames.contains(e.key))
                    e.key as String: (e.value as num).toInt(),
              }
            : const {},
        cookies: allCookies
            ? Map<String, String>.of(cookies)
            : {
                for (final name in _portalCookieNames)
                  if (cookies[name] != null) name: cookies[name]!,
              },
      );
    } on OfficialMemberInfoException {
      rethrow;
    } catch (_) {
      return null;
    }
  }
}
