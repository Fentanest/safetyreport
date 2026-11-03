import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/ownership/support_summary.dart';
import 'package:safetyreport/community/cloud_availability.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    CloudAvailability.shared = null;
  });
  final example =
      (jsonDecode(
                File(
                  'test/fixtures/ownership/support-summary-1f701a69.json',
                ).readAsStringSync(),
              )
              as Map)
          .cast<String, Object?>();
  final request = (example['request'] as Map).cast<String, Object?>();
  final response = (example['response'] as Map).cast<String, Object?>();
  test(
    'exact frozen 1f701a69 request/response through authenticated account client',
    () async {
      var calls = 0;
      final client = CommunityAccountClient(
        supabaseUrl: 'https://fixture.test',
        publishableKey: 'public',
        client: MockClient((r) async {
          calls++;
          expect(r.method, example['method']);
          expect(r.url.path, '/functions/v1${example['path']}');
          expect(r.headers['Authorization'], 'Bearer synthetic');
          final body = jsonDecode(r.body) as Map;
          expect(body.keys.toSet(), request.keys.toSet());
          expect(body['protocol'], 3);
          expect(body['inquiry_id'], request['inquiry_id']);
          expect(body['app_version'], request['app_version']);
          expect(body['include_evidence'], true);
          expect(body['request_id'], matches(RegExp(r'^[0-9a-f-]{36}$')));
          return http.Response.bytes(
            utf8.encode(jsonEncode(response)),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      final result = await client.ownershipSupportSummary(
        accessToken: 'synthetic',
        inquiryId: request['inquiry_id'] as String,
        appVersion: request['app_version'] as String,
      );
      expect(calls, 1);
      expect(
        result.summary!.toJson()['evidence'],
        (response['summary'] as Map)['evidence'],
      );
      expect(result.summary!.compactJson, isNot(contains('account_upload')));
    },
  );
  test(
    'foreign/missing generic error, malformed and over-limit response do not export',
    () async {
      for (final mode in ['404', 'unknown', 'oversize']) {
        final client = CommunityAccountClient(
          supabaseUrl: 'https://fixture.test',
          publishableKey: 'public',
          client: MockClient(
            (r) async => switch (mode) {
              '404' => http.Response(
                jsonEncode({
                  'error': {
                    'code': 'ownership_case_unavailable',
                    'retryable': false,
                  },
                }),
                404,
              ),
              'unknown' => http.Response.bytes(
                utf8.encode(jsonEncode({...response, 'owner_id': 'CANARY'})),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              ),
              _ => http.Response(' ' * 32769, 200),
            },
          ),
        );
        await expectLater(
          client.ownershipSupportSummary(
            accessToken: 'synthetic',
            inquiryId: request['inquiry_id'] as String,
            appVersion: request['app_version'] as String,
          ),
          throwsA(
            mode == 'unknown'
                ? isA<FormatException>()
                : isA<CommunityAccountError>(),
          ),
        );
      }
    },
  );
  test('response summary=null is allowed only with allowed control', () {
    final allowed = {
      ...response,
      'account_upload': {
        'state': 'allowed',
        'reason': null,
        'inquiry_id': null,
        'revision': '8',
        'blocked_at': null,
      },
      'summary': null,
    };
    expect(
      OwnershipSupportResponse.parse(
        allowed,
        inquiryId: request['inquiry_id'] as String,
        appVersion: request['app_version'] as String,
      ).summary,
      isNull,
    );
    expect(
      () => OwnershipSupportResponse.parse(
        {...response, 'summary': null},
        inquiryId: request['inquiry_id'] as String,
        appVersion: request['app_version'] as String,
      ),
      throwsFormatException,
    );
  });
}
