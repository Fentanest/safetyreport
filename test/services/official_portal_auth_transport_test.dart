import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/official_portal_auth_transport.dart';

// Pre-extraction Android request construction, retained as local wire oracle.
Future<OfficialPortalAuthResponse> original(
  HttpClient client,
  Uri uri,
  Map<String, String> headers,
  String? body,
  List<Cookie> cookies,
) async {
  final req = body == null
      ? await client.getUrl(uri)
      : await client.postUrl(uri);
  req.followRedirects = false;
  headers.forEach((k, v) => req.headers.set(k, v));
  if (body != null) {
    req.headers.contentType = ContentType(
      'application',
      'x-www-form-urlencoded',
      charset: 'utf-8',
    );
    for (final cookie in cookies) {
      req.cookies.add(cookie);
    }
    req.headers.contentLength = utf8.encode(body).length;
    req.write(body);
  }
  final res = await req.close().timeout(const Duration(seconds: 15));
  Future<String> read() async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in res) {
      if (bytes.length + chunk.length > 1024 * 1024) {
        throw const FormatException('인증 응답이 너무 큽니다.');
      }
      bytes.add(chunk);
    }
    return utf8.decode(bytes.takeBytes());
  }

  final text = await read().timeout(const Duration(seconds: 15));
  return OfficialPortalAuthResponse(res.statusCode, res.cookies, text);
}

void main() {
  test(
    'local wire records and responses match pre-extraction Android for RSA/login/refresh/errors/redirect',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final records = <Map<String, Object>>[];
      server.listen((req) async {
        final headers = <String, List<String>>{};
        req.headers.forEach((name, values) => headers[name] = values);
        records.add({
          'method': req.method,
          'path': req.uri.toString(),
          'headers': headers,
          'body': await utf8.decoder.bind(req).join(),
        });
        req.response.statusCode = switch (req.uri.path) {
          '/bad' => 401,
          '/redirect' => 302,
          _ => 200,
        };
        if (req.uri.path == '/redirect') {
          req.response.headers.set('location', '/forbidden');
        }
        req.response.headers.add('set-cookie', 'WMONID=one; Path=/');
        req.response.headers.add(
          'set-cookie',
          '__Host-safepeople.accessToken=two; Expires=Wed, 09 Jun 2099 10:18:14 GMT; Path=/; Secure',
        );
        req.response.headers.add(
          'set-cookie',
          '__Host-safepeople.refreshToken=; Max-Age=0; Path=/; Secure',
        );
        req.response.write('{"access_token":"synthetic","expires_in":599}');
        await req.response.close();
      });
      final old = HttpClient()..connectionTimeout = const Duration(seconds: 15);
      final next = IoOfficialPortalAuthTransport(
        HttpClient()..connectionTimeout = const Duration(seconds: 15),
      );
      try {
        for (final path in [
          '/rsa',
          '/login',
          '/refresh',
          '/bad',
          '/redirect',
        ]) {
          final uri = Uri.parse('http://127.0.0.1:${server.port}$path');
          const headers = {
            'User-Agent': 'android-fixture',
            'Referer': 'https://www.safetyreport.go.kr/',
            'X-Requested-With': 'XMLHttpRequest',
          };
          final body = path == '/rsa'
              ? null
              : 'client_id=web&grant_type=${path == '/refresh' ? 'refresh_token' : 'password'}&fixture=%ED%95%9C';
          final cookies = [
            Cookie('WMONID', 'selected'),
            Cookie('JSESSIONID', 'member'),
          ];
          final before = await original(old, uri, headers, body, cookies);
          final after = body == null
              ? await next.get(uri, headers)
              : await next.post(uri, headers, body, cookies);
          expect(records[records.length - 1], records[records.length - 2]);
          expect(after.statusCode, before.statusCode);
          expect(after.body, before.body);
          expect(
            after.cookies.map((c) => c.toString()),
            before.cookies.map((c) => c.toString()),
          );
          expect(
            after.cookies
                .singleWhere((c) => c.name == '__Host-safepeople.accessToken')
                .expires,
            isNotNull,
          );
          expect(
            after.cookies
                .singleWhere((c) => c.name == '__Host-safepeople.refreshToken')
                .maxAge,
            0,
          );
        }
        expect(records, hasLength(10));
        expect(records.any((r) => r['path'] == '/forbidden'), isFalse);
      } finally {
        old.close(force: true);
        await next.closeAndWait();
        await server.close(force: true);
      }
    },
  );

  test('iOS portal POST omits the Cookie header when there are no cookies', () {
    final none = IosOfficialPortalAuthTransport.postHeaders(const {
      'User-Agent': 'ua',
    }, const []);
    expect(none.containsKey('Cookie'), isFalse);
    final some = IosOfficialPortalAuthTransport.postHeaders(const {}, [
      Cookie('WMONID', 'a'),
      Cookie('JSESSIONID', 'b'),
    ]);
    expect(some['Cookie'], 'WMONID=a; JSESSIONID=b');
  });

  test('body limit and invalid UTF8 retain the same typed failure', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      req.response.add(
        req.uri.path == '/large' ? List.filled(1024 * 1024 + 1, 65) : [255],
      );
      await req.response.close();
    });
    try {
      for (final path in ['/large', '/utf8']) {
        final uri = Uri.parse('http://127.0.0.1:${server.port}$path');
        final old = HttpClient();
        final next = IoOfficialPortalAuthTransport(HttpClient());
        try {
          await expectLater(
            original(old, uri, {}, null, []),
            throwsFormatException,
          );
          await expectLater(next.get(uri, {}), throwsFormatException);
        } finally {
          old.close(force: true);
          await next.closeAndWait();
        }
      }
    } finally {
      await server.close(force: true);
    }
  });
}
