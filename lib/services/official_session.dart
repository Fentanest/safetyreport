import 'dart:convert';
import 'dart:io';

/// 공식 사이트 토큰과 서버 세션을 한 저장 단위로 묶는다. 로그에 출력하지 않는다.
///
/// 포털 세션은 [cookieNames] 두 개만 다룬다. 앱용 세션([allCookies] true)은 공식 앱의 쿠키 저장소처럼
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
  });
  final String token;
  final String username;
  final String epoch;
  final int? expiresAt;
  final Map<String, String> cookies;
  final bool allCookies;

  /// 앱용 세션([allCookies])의 쿠키별 만료 시각(epoch ms). `Max-Age`/`Expires`가 없던 쿠키(세션 쿠키)는 없다.
  /// 만료된 쿠키는 보내지 않는다. Path·Domain 은 보존하지 않는다(앱용 주소 한 곳에만 보내므로).
  final Map<String, int> cookieExpiry;

  bool _live(String name) {
    final at = cookieExpiry[name];
    return at == null || at > DateTime.now().millisecondsSinceEpoch;
  }

  bool get ready =>
      token.isNotEmpty && (cookies['JSESSIONID']?.isNotEmpty ?? false);
  String get cookieHeader => [
    for (final name in allCookies ? cookies.keys : cookieNames)
      if ((cookies[name]?.isNotEmpty ?? false) && (!allCookies || _live(name)))
        '$name=${cookies[name]}',
  ].join('; ');
  static const cookieNames = ['JSESSIONID', 'WMONID'];

  static Map<String, String> mergeCookies(
    Map<String, String> previous,
    Iterable<Cookie> updates, {
    bool allCookies = false,
  }) {
    final result = Map<String, String>.of(previous);
    for (final c in updates) {
      if (!allCookies && !cookieNames.contains(c.name)) continue;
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
    if (cookieExpiry.isNotEmpty) 'cookie_expiry': cookieExpiry,
  });
  static OfficialSession? decode(String? raw, {bool allCookies = false}) {
    try {
      final m = jsonDecode(raw!) as Map;
      final cookies = (m['cookies'] as Map).cast<String, String>();
      return OfficialSession(
        token: m['token'] as String,
        username: m['username'] as String,
        epoch: m['epoch'] as String,
        expiresAt: m['expires_at'] as int?,
        allCookies: allCookies,
        cookieExpiry: allCookies && m['cookie_expiry'] is Map
            ? (m['cookie_expiry'] as Map).map(
                (k, v) => MapEntry(k as String, (v as num).toInt()),
              )
            : const {},
        cookies: allCookies
            ? Map<String, String>.of(cookies)
            : {
                for (final name in cookieNames)
                  if (cookies[name] != null) name: cookies[name]!,
              },
      );
    } catch (_) {
      return null;
    }
  }
}
