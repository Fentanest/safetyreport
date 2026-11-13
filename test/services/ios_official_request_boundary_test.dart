import 'dart:io';
import 'package:safetyreport/services/sunwi_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/services/attachment_cache.dart';
import 'package:safetyreport/services/photo_capture_time.dart';
import 'package:safetyreport/services/safepeople_api_service.dart';
import 'package:safetyreport/services/safepeople_client_identity.dart';
import 'package:safetyreport/services/standalone_api_service.dart';
import 'package:safetyreport/services/server_error_message.dart';
import 'package:safetyreport/services/db_optimize.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.iOS);
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    SafepeopleApiService.httpClientFactoryForTest = null;
  });
  test(
    'support wait reaches Exception-only handlers with a user message',
    () async {
      Exception? caught;
      try {
        await SafepeopleApiService.officialFileHeaders(
          Uri.parse('https://m.safetyreport.go.kr/fileDown/photo.jpg'),
        );
      } on Exception catch (error) {
        caught = error;
      }
      expect(caught, isA<OfficialIosIdentityPending>());
      expect(
        userErrorMessage(caught!, fallback: 'fallback'),
        caught.toString(),
      );
      expect(caught.toString(), '이 기기에서는 안전신문고 연결을 아직 지원하지 않아요.');
    },
  );
  test(
    'optimization detail tear-off preserves support guidance without a request',
    () async {
      var sent = 0;
      SafepeopleApiService.httpClientFactoryForTest = () =>
          MockClient((_) async {
            sent++;
            return http.Response('{}', 200);
          });
      // 지원 대기는 결과 객체의 note 로 낮추지 않고(다음 신고로 넘어가게 됨) 같은 종류로 올려 마지막
      // 경계(최적화 상태 문구)가 정해진 안내를 보이게 한다. 안내 보존·무전송 요구는 그대로다.
      await expectLater(
        DbOptimize.fetchEnvelope(
          'synthetic',
          attempts: 1,
          interval: Duration.zero,
        ),
        throwsA(
          isA<OfficialIosIdentityPending>().having(
            (e) => e.message,
            'guidance',
            OfficialIosIdentityPending().message,
          ),
        ),
      );
      expect(sent, 0);
    },
  );
  test(
    'iOS identity builders stop instead of emitting Android or anonymous identity',
    () async {
      expect(
        () => SafepeopleClientIdentity.fileHeaders(''),
        throwsA(isA<OfficialIosIdentityPending>()),
      );
      expect(
        () => SafepeopleClientIdentity.jsonHeaders(''),
        throwsA(isA<OfficialIosIdentityPending>()),
      );
      expect(
        () => SafepeopleClientIdentity.body('api/singo/mySingoList', {}),
        throwsA(isA<OfficialIosIdentityPending>()),
      );
      await expectLater(
        SafepeopleClientIdentity.head(),
        throwsA(isA<OfficialIosIdentityPending>()),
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
          throwsA(isA<OfficialIosIdentityPending>()),
        );
        await expectLater(
          SafepeopleApiService.openAttachment(uri, client),
          throwsA(isA<OfficialIosIdentityPending>()),
        );
        await expectLater(
          SafepeopleApiService.fetchAttachment(uri),
          throwsA(isA<OfficialIosIdentityPending>()),
        );
        await expectLater(
          StandaloneApiService.fetchOfficialAttachment(uri),
          throwsA(isA<OfficialIosIdentityPending>()),
        );
        await expectLater(
          fetchCaptureTime(uri.toString(), client: client),
          throwsA(isA<OfficialIosIdentityPending>()),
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
          throwsA(isA<OfficialIosIdentityPending>()),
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
        throwsA(isA<OfficialIosIdentityPending>()),
      );
      expect(sent, 0);
    },
  );
  test(
    'unprepared public portal photos ratings and nationwide statistics never send',
    () async {
      var sent = 0;
      final client = MockClient((_) async {
        sent++;
        return http.Response('{}', 200);
      });
      StandaloneApiService.httpClientFactoryForTest = () => client;
      final uri = Uri.https('www.safetyreport.go.kr', '/fileDown/restored.jpg');
      try {
        await expectLater(
          fetchCaptureTime(uri.toString(), client: client),
          throwsA(isA<OfficialIosIdentityPending>()),
        );
        await expectLater(
          StandaloneApiService.fetchOfficialAttachment(uri),
          throwsA(isA<OfficialIosIdentityPending>()),
        );
        await expectLater(
          SunwiService.fetchStandalone(),
          throwsA(isA<OfficialIosIdentityPending>()),
        );
        expect(
          () => SafepeopleClientIdentity.requireSupportedUri(
            Uri.https(
              'www.safetyreport.go.kr',
              '/api/v1/portal/statistics/satisfactionstatistics',
            ),
          ),
          throwsA(isA<OfficialIosIdentityPending>()),
        );
        expect(
          () => SafepeopleClientIdentity.requireSupportedUri(
            Uri.https('safetyreport.go.kr', '/fileDown/restored.jpg'),
          ),
          throwsA(isA<OfficialIosIdentityPending>()),
        );
        expect(sent, 0);
      } finally {
        StandaloneApiService.httpClientFactoryForTest = null;
        client.close();
      }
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
