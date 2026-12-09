import 'dart:async';

import 'package:http/http.dart' as http;

/// A test/staging-only HTTP wrapper that forwards only to one exact origin.
///
/// The soak test must never reach a real service. This guard compares the
/// request against one allowed origin by scheme, authority (case-sensitive,
/// so `user@host`, `host.` and explicit/foreign ports differ), and normalized
/// host/port. It does not follow redirects and rejects any redirect response
/// so a 301/302/307/308 cannot move the request to another host.
class AllowlistedHttpClient extends http.BaseClient {
  AllowlistedHttpClient(this.inner, {required String allowedOrigin})
    : allowedOrigin = Uri.parse(allowedOrigin);

  final http.Client inner;
  final Uri allowedOrigin;

  /// Requests that passed and were actually handed to [inner].
  int forwarded = 0;

  /// Requests refused before any inner send (external transfer stays 0).
  int blocked = 0;

  /// Whether the raw URL names exactly the allowed scheme and authority.
  /// Checked before parsing so a case variant of the host or scheme is
  /// refused even though [Uri] would otherwise normalize it away.
  bool allowsRaw(String raw) {
    final schemeEnd = raw.indexOf('://');
    if (schemeEnd <= 0) return false;
    if (raw.substring(0, schemeEnd) != allowedOrigin.scheme) return false;
    final rest = raw.substring(schemeEnd + 3);
    final slash = rest.indexOf('/');
    final authority = slash < 0 ? rest : rest.substring(0, slash);
    if (authority != allowedOrigin.authority) return false;
    final parsed = Uri.tryParse(raw);
    return parsed != null &&
        parsed.scheme == allowedOrigin.scheme &&
        parsed.host == allowedOrigin.host &&
        parsed.port == allowedOrigin.port &&
        parsed.userInfo.isEmpty &&
        parsed.host.endsWith('.') == false;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!allowsRaw(request.url.toString())) {
      blocked++;
      throw const _BlockedRequest('origin_not_allowed');
    }
    request.followRedirects = false;
    final response = await inner.send(request);
    if (const {301, 302, 303, 307, 308}.contains(response.statusCode)) {
      blocked++;
      throw const _BlockedRequest('redirect_forbidden');
    }
    forwarded++;
    return response;
  }
}

class _BlockedRequest implements Exception {
  const _BlockedRequest(this.code);
  final String code;
  @override
  String toString() => 'blocked_request:$code';
}
