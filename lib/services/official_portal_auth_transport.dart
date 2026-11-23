import 'package:flutter/foundation.dart' show visibleForTesting;
import 'dart:typed_data';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'official_ios_transport.dart';
import 'official_session.dart';
import 'official_ios_failure.dart';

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
  void close({bool force = false, bool timeout = false});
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
  void close({bool force = false, bool timeout = false}) =>
      client.close(force: force);
  @override
  Future<void> closeAndWait() async => close(force: true);
}

/// iOS implementation is connected only behind the identity fixture gate.

class IosOfficialPortalAuthTransport implements OfficialPortalAuthTransport {
  final _client = OfficialIosClient(limit: 1024 * 1024);
  @override
  Future<OfficialPortalAuthResponse> get(
    Uri uri,
    Map<String, String> headers,
  ) => _send(http.Request('GET', uri)..headers.addAll(headers));
  @override
  Future<OfficialPortalAuthResponse> post(
    Uri uri,
    Map<String, String> headers,
    String body,
    Iterable<Cookie> cookies,
  ) => _send(
    http.Request('POST', uri)
      ..headers.addAll(postHeaders(headers, cookies))
      ..body = body,
  );

  /// 쿠키가 없으면 Cookie 헤더를 아예 넣지 않는다(빈 값을 보내지 않는다).
  @visibleForTesting
  static Map<String, String> postHeaders(
    Map<String, String> headers,
    Iterable<Cookie> cookies,
  ) {
    final cookie = cookies.map((c) => '${c.name}=${c.value}').join('; ');
    return {
      ...headers,
      'Content-Type': 'application/x-www-form-urlencoded; charset=utf-8',
      if (cookie.isNotEmpty) 'Cookie': cookie,
    };
  }

  Future<OfficialPortalAuthResponse> _send(http.Request request) async {
    request.followRedirects = false;
    try {
      final response = await _client
          .send(request)
          .timeout(const Duration(seconds: 15));
      final bytes = await response.stream.toBytes().timeout(
        const Duration(seconds: 15),
      );
      return OfficialPortalAuthResponse(
        response.statusCode,
        OfficialSession.parseSetCookie(response.headers['set-cookie']).toList(),
        utf8.decode(bytes),
      );
    } on TimeoutException {
      await awaitOfficialIosCleanup(
        () => _client.closeAndWait(timeout: true),
        primary: const OfficialIosTransportException('timeout'),
      );
      throw const OfficialIosTransportException('timeout');
    }
  }

  @override
  void close({bool force = false, bool timeout = false}) {
    // 동일한 cached 종료 Future를 최종 closeAndWait 소유자에게 남긴 채 즉시 관찰한다.
    unawaited(
      _client
          .closeAndWait(timeout: timeout)
          .then<void>((_) {}, onError: (Object _) {}),
    );
  }

  @override
  Future<void> closeAndWait() => _client.closeAndWait();
}
