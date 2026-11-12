import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/services/attachment_cache.dart';
import 'package:safetyreport/services/photo_capture_time.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/standalone_api_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.iOS);
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    SafepeopleApiService.httpClientFactoryForTest = null;
  });
  test(
    'iOS identity builders stop instead of emitting Android or anonymous identity',
    () async {
      expect(
        () => SafepeopleClientIdentity.fileHeaders(''),
        throwsUnsupportedError,
      );
      expect(
        () => SafepeopleClientIdentity.jsonHeaders(''),
        throwsUnsupportedError,
      );
      expect(
        () => SafepeopleClientIdentity.body('api/singo/mySingoList', {}),
        throwsUnsupportedError,
      );
      await expectLater(
        SafepeopleClientIdentity.head(),
        throwsUnsupportedError,
      );
    },
  );
  for (final path in [
    '/fileDown/photo.jpg',
    '/fileDown/video.mp4?token=synthetic',
    '/api/singo/mySingoList',
    '/api/singo/mySingoDetail',
    '/other/image.jpg',
  ]) {
    test(
      'iOS restored mobile URL $path produces zero outgoing requests',
      () async {
        final uri = Uri.parse('https://m.safetyreport.go.kr$path');
        var sent = 0;
        final client = MockClient((request) async {
          sent++;
          return http.Response('', 200);
        });
        SafepeopleApiService.httpClientFactoryForTest = () => client;
        await expectLater(
          SafepeopleApiService.officialFileHeaders(uri),
          throwsUnsupportedError,
        );
        await expectLater(
          SafepeopleApiService.openAttachment(uri, client),
          throwsUnsupportedError,
        );
        await expectLater(
          SafepeopleApiService.fetchAttachment(uri),
          throwsUnsupportedError,
        );
        await expectLater(
          StandaloneApiService.fetchOfficialAttachment(uri),
          throwsUnsupportedError,
        );
        await expectLater(
          fetchCaptureTime(uri.toString(), client: client),
          throwsUnsupportedError,
        );
        await expectLater(
          AttachmentCache.fetch(
            root: Directory.systemTemp,
            uri: uri,
            scope: 'ios-boundary',
            headers: {},
            isCancelled: () => false,
            clientFactory: () => client,
          ),
          throwsUnsupportedError,
        );
        expect(sent, 0);
        client.close();
      },
    );
  }
  test(
    'iOS detail request stops before credentials, even with an injected transport',
    () async {
      var sent = 0;
      SafepeopleApiService.httpClientFactoryForTest = () =>
          MockClient((_) async {
            sent++;
            return http.Response('{}', 200);
          });
      await expectLater(
        SafepeopleApiService.fetchDetail(
          'synthetic',
          previous: () async => null,
        ),
        throwsUnsupportedError,
      );
      expect(sent, 0);
    },
  );
  test('Android official identity remains byte-for-byte unchanged', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    expect(SafepeopleClientIdentity.fileHeaders('cookie=synthetic'), {
      'User-Agent': 'TECH_REAL',
      'Accept-Encoding': 'gzip',
      'Cookie': 'cookie=synthetic',
    });
    expect(SafepeopleClientIdentity.jsonHeaders('')['User-Agent'], 'TECH_REAL');
  });
  test('iOS external image hosts remain available', () {
    expect(
      () => SafepeopleClientIdentity.requireSupportedUri(
        Uri.parse('https://map.example.test/photo.jpg'),
      ),
      returnsNormally,
    );
  });
}
