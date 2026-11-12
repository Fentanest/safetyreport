import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';

/// 인증 응답만 담는다. 요청/계정/식별정보를 저장 원본으로 전달하지 않는다.
class OfficialPortalAuthResponse {
  const OfficialPortalAuthResponse(this.statusCode, this.cookies, this.body);
  final int statusCode;
  final List<Cookie> cookies;
  final String body;
}

abstract class OfficialPortalAuthTransport {
  Future<OfficialPortalAuthResponse> get(Uri uri, Map<String, String> headers);
  Future<OfficialPortalAuthResponse> post(
    Uri uri,
    Map<String, String> headers,
    String body,
    Iterable<Cookie> cookies,
  );
  void close({bool force = false});
  Future<void> closeAndWait();
}

/// Android의 dart:io 요청 구성·쿠키·타이머·본문 상한을 그대로 유지한다.
class IoOfficialPortalAuthTransport implements OfficialPortalAuthTransport {
  IoOfficialPortalAuthTransport(this.client);
  final HttpClient client;
  @override
  Future<OfficialPortalAuthResponse> get(
    Uri uri,
    Map<String, String> headers,
  ) async {
    final req = await client.getUrl(uri);
    req.followRedirects = false;
    headers.forEach((k, v) => req.headers.set(k, v));
    return _read(await req.close().timeout(const Duration(seconds: 15)));
  }

  @override
  Future<OfficialPortalAuthResponse> post(
    Uri uri,
    Map<String, String> headers,
    String body,
    Iterable<Cookie> cookies,
  ) async {
    final req = await client.postUrl(uri);
    req.followRedirects = false;
    headers.forEach((k, v) => req.headers.set(k, v));
    req.headers.contentType = ContentType(
      'application',
      'x-www-form-urlencoded',
      charset: 'utf-8',
    );
    req.cookies.addAll(cookies);
    req.headers.contentLength = utf8.encode(body).length;
    req.write(body);
    return _read(await req.close().timeout(const Duration(seconds: 15)));
  }

  static Future<OfficialPortalAuthResponse> _read(
    HttpClientResponse response,
  ) async {
    final text = await _boundedBody(
      response,
    ).timeout(const Duration(seconds: 15));
    return OfficialPortalAuthResponse(
      response.statusCode,
      response.cookies,
      text,
    );
  }

  static Future<String> _boundedBody(Stream<List<int>> response) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response) {
      if (bytes.length + chunk.length > 1024 * 1024) {
        throw const FormatException('인증 응답이 너무 큽니다.');
      }
      bytes.add(chunk);
    }
    return utf8.decode(bytes.takeBytes());
  }

  @override
  void close({bool force = false}) => client.close(force: force);
  @override
  Future<void> closeAndWait() async => close(force: true);
}
