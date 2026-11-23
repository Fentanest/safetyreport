// 실제 KakaoSdkBackend가 SDK 호출로 이어지는지 검증한다.
//
// 플랫폼 채널(pigeon)과 HTTP(kauth/kapi → 로컬 HTTP 서버) 경계만 시험용으로
// 받는다. 206·Supabase·정부 서버를 쓰지 않는다. 번호·토큰·키는 로그에 적지
// 않는다(서버는 고정값, 단언은 모양·도달만 본다).
import '../support/kakao_owner.dart';

import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:safetyreport/services/local_owner/direct_kakao_owner.dart';
import 'package:safetyreport/services/local_owner/local_owner_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

/// 존·전역 mock 밖의 직접 HTTP를 막는다(flutter_test 전역 mock 대신).
/// kakao 목적지는 [withKakao] 존의 [_RewriteClient]로만 나간다.
class _DenyHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      throw const SocketException('blocked: no direct network in owner tests');
}

/// pigeon type-129(PlatformData) 인코딩 재현. 실제 SDK의 codec이 읽는다.
class _PlatformDataFields {
  _PlatformDataFields(this.fields);
  final List<Object?> fields;
}

class _PigeonTestCodec extends StandardMessageCodec {
  const _PigeonTestCodec();

  @override
  Object? readValueOfType(int type, ReadBuffer buffer) =>
      type == 129 ? readValue(buffer) : super.readValueOfType(type, buffer);

  @override
  void writeValue(WriteBuffer buffer, Object? value) {
    if (value is _PlatformDataFields) {
      buffer.putUint8(129);
      writeValue(buffer, value.fields);
    } else {
      super.writeValue(buffer, value);
    }
  }
}

/// kauth/kapi 목적지만 로컬 시험 서버로 돌리는 HttpClient. 나머지는 그대로.
class _RewriteClient implements HttpClient {
  // [_inner]는 시험 존 밖·전역 mock 밖에서 만든 실제 client다. 존 안에서나
  // 전역 mock 밑에서 HttpClient()를 부르면 mock/fake가 다시 만들어진다.
  _RewriteClient(this.port, this._inner);

  final int port;
  final HttpClient _inner;

  Uri _rewrite(Uri url) {
    if (url.host == 'kauth.kakao.com' || url.host == 'kapi.kakao.com') {
      return url.replace(scheme: 'http', host: '127.0.0.1', port: port);
    }
    return url;
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _inner.openUrl(method, _rewrite(url));

  @override
  Future<HttpClientRequest> open(String method, String host, int port, String path) =>
      _inner.open(method, host, port, path);

  @override
  Future<HttpClientRequest> get(String host, int port, String path) =>
      _inner.get(host, port, path);

  @override
  Future<HttpClientRequest> getUrl(Uri url) => _inner.getUrl(_rewrite(url));

  @override
  Future<HttpClientRequest> post(String host, int port, String path) =>
      _inner.post(host, port, path);

  @override
  Future<HttpClientRequest> postUrl(Uri url) => _inner.postUrl(_rewrite(url));

  @override
  Future<HttpClientRequest> put(String host, int port, String path) =>
      _inner.put(host, port, path);

  @override
  Future<HttpClientRequest> putUrl(Uri url) => _inner.putUrl(_rewrite(url));

  @override
  Future<HttpClientRequest> delete(String host, int port, String path) =>
      _inner.delete(host, port, path);

  @override
  Future<HttpClientRequest> deleteUrl(Uri url) =>
      _inner.deleteUrl(_rewrite(url));

  @override
  Future<HttpClientRequest> head(String host, int port, String path) =>
      _inner.head(host, port, path);

  @override
  Future<HttpClientRequest> headUrl(Uri url) => _inner.headUrl(_rewrite(url));

  @override
  Future<HttpClientRequest> patch(String host, int port, String path) =>
      _inner.patch(host, port, path);

  @override
  Future<HttpClientRequest> patchUrl(Uri url) =>
      _inner.patchUrl(_rewrite(url));

  @override
  void addCredentials(Uri url, String realm, HttpClientCredentials credentials) =>
      _inner.addCredentials(url, realm, credentials);

  @override
  void addProxyCredentials(String host, int port, String realm, HttpClientCredentials credentials) =>
      _inner.addProxyCredentials(host, port, realm, credentials);

  @override
  set authenticate(Future<bool> Function(Uri url, String scheme, String? realm)? f) =>
      _inner.authenticate = f;

  @override
  set authenticateProxy(Future<bool> Function(String host, int port, String scheme, String? realm)? f) =>
      _inner.authenticateProxy = f;

  @override
  set badCertificateCallback(bool Function(X509Certificate cert, String host, int port)? callback) =>
      _inner.badCertificateCallback = callback;

  @override
  set connectionFactory(
      Future<ConnectionTask<Socket>> Function(Uri url, String? proxyHost, int? proxyPort)? f) =>
      _inner.connectionFactory = f;

  @override
  set findProxy(String Function(Uri url)? f) => _inner.findProxy = f;

  @override
  set keyLog(Function(String line)? callback) => _inner.keyLog = callback;

  @override
  Duration get idleTimeout => _inner.idleTimeout;

  @override
  set idleTimeout(Duration value) => _inner.idleTimeout = value;

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;

  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;

  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;

  @override
  set maxConnectionsPerHost(int? value) => _inner.maxConnectionsPerHost = value;

  @override
  bool get autoUncompress => _inner.autoUncompress;

  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;

  @override
  String? get userAgent => _inner.userAgent;

  @override
  set userAgent(String? value) => _inner.userAgent = value;

  @override
  void close({bool force = false}) => _inner.close(force: force);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  const talkChannel =
      'dev.flutter.pigeon.kakao_flutter_sdk_common.CommonHostApi.isKakaoTalkAvailable';
  const platformChannel =
      'dev.flutter.pigeon.kakao_flutter_sdk_common.CommonHostApi.getPlatformData';
  const talkLoginChannel =
      'dev.flutter.pigeon.kakao_flutter_sdk_auth.AuthHostApi.authorizeWithKakaoTalk';
  const accountLoginChannel =
      'dev.flutter.pigeon.kakao_flutter_sdk_auth.AuthHostApi.authorize';

  late HttpServer server;
  late int port;
  late HttpClient realClient;
  final hits = <String>[];
  bool? talkNoncePassed;
  bool? directPromptPassed;
  bool? directNoncePassed;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    // flutter_test 전역 HTTP mock 밑에서는 실제 client를 만들 수 없으니,
    // 잠깐 내려놓고 만든 뒤 deny-all로 되돌린다(같은 파일 안의 직접 HTTP 차단 유지).
    HttpOverrides.global = null;
    realClient = HttpClient();
    HttpOverrides.global = _DenyHttp();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    port = server.port;
    server.listen((request) async {
      final path = request.uri.path;
      hits.add('${request.method} $path');
      request.response.headers.contentType = ContentType.json;
      if (request.method == 'POST' && path == '/oauth/token') {
        await request.drain();
        request.response.write(jsonEncode({
          'token_type': 'bearer',
          'access_token': 'test-access',
          'expires_in': 3600,
          'refresh_token': 'test-refresh',
          'refresh_token_expires_in': 3600,
          'scope': 'test',
        }));
      } else if (request.method == 'GET' && path == '/v2/user/me') {
        request.response.write(jsonEncode({'id': 910001}));
      } else {
        request.response.statusCode = HttpStatus.notFound;
        request.response.write('{"error":"unexpected"}');
      }
      await request.response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
  });

  void mockPigeon({required bool talkInstalled}) {
    final messenger = TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger;
    messenger.setMockMessageHandler(platformChannel, (_) async {
      return const _PigeonTestCodec().encodeMessage([
        _PlatformDataFields([
          Uint8List.fromList([1, 2, 3, 4]),
          'test-origin',
          'test-ka',
          '1.0.0-test',
          null,
        ]),
      ]);
    });
    messenger.setMockMessageHandler(talkChannel, (_) async {
      return const StandardMessageCodec().encodeMessage([talkInstalled]);
    });
    messenger.setMockMessageHandler(talkLoginChannel, (message) async {
      final arguments = const _PigeonTestCodec().decodeMessage(message) as List;
      final nonce = arguments[4];
      talkNoncePassed = nonce is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(nonce);
      return const StandardMessageCodec().encodeMessage(
          ['kakaoTESTKEY://oauth?code=test-code-talk']);
    });
    messenger.setMockMessageHandler(accountLoginChannel, (message) async {
      final args = const StandardMessageCodec().decodeMessage(message) as List;
      final params = Uri.parse(args.first as String).queryParameters;
      directPromptPassed = params['prompt'] == 'login';
      directNoncePassed = RegExp(r'^[0-9a-f]{64}$')
          .hasMatch(params['nonce'] ?? '');
      return const StandardMessageCodec().encodeMessage([
        'kakaoTESTKEY://oauth?code=test-code-account',
      ]);
    });
  }

  Future<T> withKakao<T>(Future<T> Function() body) {
    return HttpOverrides.runZoned(
      body,
      createHttpClient: (_) => _RewriteClient(port, realClient),
    );
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    hits.clear();
    talkNoncePassed = null;
    directPromptPassed = null;
    directNoncePassed = null;
  });

  group('KakaoSdkBackend (real)', () {
    test('isKakaoTalkInstalled reaches the SDK channel', () async {
      mockPigeon(talkInstalled: true);
      final backend = KakaoSdkBackend();
      await backend.ensureInitialized('test-key');
      expect(await backend.isKakaoTalkInstalled(), isTrue);
    });

    test('verify via talk: login + me reach SDK/HTTP, id stored', () async {
      mockPigeon(talkInstalled: true);
      final owner = DirectKakaoOwner(
        backend: KakaoSdkBackend(),
        nativeAppKey: 'test-key',
      );
      final result = await withKakao(
        () => owner.verify(interaction: acceptTestOwner, current: () => true),
      );
      expect(result, isA<LocalOwnerVerified>());
      expect(talkNoncePassed, isTrue);
      expect((result as LocalOwnerVerified).memberId, '910001');
      expect(
        hits.any((h) => h == 'POST /oauth/token'),
        isTrue,
        reason: 'token HTTP must be attempted: $hits',
      );
      expect(
        hits.any((h) => h == 'GET /v2/user/me'),
        isTrue,
        reason: 'me HTTP must be attempted: $hits',
      );
      expect(await owner.currentKakaoId(), isNull);
      expect(await owner.accept(result, current: () async => true), isTrue);
      expect(await owner.currentKakaoId(), '910001');
    });

    test(
      'direct account choice forces login even when Talk is installed',
      () async {
        mockPigeon(talkInstalled: true);
        final owner = DirectKakaoOwner(
          backend: KakaoSdkBackend(),
          nativeAppKey: 'test-key',
        );
        final result = await withKakao(
          () => owner.verify(
            interaction: (
              chooseMethod: (talkAvailable) async {
                expect(talkAvailable, isTrue);
                return KakaoLoginMethod.account;
              },
              confirm: acceptTestOwner.confirm,
            ),
            current: () => true,
          ),
        );
        expect(result, isA<LocalOwnerVerified>());
        expect(directPromptPassed, isTrue);
        expect(directNoncePassed, isTrue);
        expect((result as LocalOwnerVerified).memberId, '910001');
      },
    );
  });
}
