import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/community/gate/community_account_client.dart';
import 'package:safetyreport/community/gate/community_client_rules.dart';
import 'package:safetyreport/services/server_error_message.dart';

void main() {
  final expected = <String, String>{
    'auth_required': kakaoSignInRequiredMessage,
    'kakao_required': kakaoSignInRequiredMessage,
    'consent_revoked': '신고내용 공유 동의가 철회됐어요. 다시 동의해 주세요.',
    'consent_outdated': '동의 내용이 바뀌었어요. 새 내용을 확인하고 다시 동의해 주세요.',
    'writer_superseded': '다른 휴대폰에서 공유를 시작했어요. 이 휴대폰에서 다시 연결해 주세요.',
    'rate_limited': '요청이 너무 많아요. 잠시 뒤 다시 시도해 주세요.',
    'busy': '지금은 서버에 연결하기 어려워요. 잠시 뒤 다시 시도해 주세요.',
    'schema_invalid': '보낼 내용을 확인하지 못했어요. 앱을 최신 버전으로 업데이트하고 다시 시도해 주세요.',
    'payload_hash_mismatch': '보낼 내용이 맞는지 확인하지 못했어요. 다시 시도해 주세요.',
    'client_upgrade_required': '앱을 최신 버전으로 업데이트해 주세요.',
  };
  for (final code in expected.keys) {
    for (final status in [401, 403, 429, 503]) {
      test(
        '$code/$status app text wins; code/retry classification preserved',
        () async {
          final body = jsonEncode({
            'error': {
              'code': code,
              'message': 'Service is busy, retry shortly.',
              'retryable': code == 'busy',
              'retryAfterSeconds': 31,
            },
          });
          final before = classifyAccountResponse(status, body, const {});
          final client = MockClient((_) async => http.Response(body, status));
          addTearDown(client.close);
          final api = CommunityAccountClient(
            supabaseUrl: 'https://fixture.test',
            publishableKey: 'fixture',
            client: client,
          );
          try {
            await api.status(accessToken: 'fixture');
            fail('Expected server error');
          } on CommunityAccountError catch (error) {
            expect(error.message, expected[code]);
            expect(error.code, before.code);
            expect(error.httpStatus, status);
            expect(error.transient, before.transient);
            expect(error.retryAfterSeconds, before.retryAfterSeconds);
          }
        },
      );
    }
  }

  for (final body in [
    {
      'error': {
        'code': 'unknown_auth_error',
        'message': 'A valid community sign-in is required.',
      },
    },
    {
      'error': {
        'code': 'unknown',
        'message': '알 수 없는 오류: Internal server error',
      },
    },
  ]) {
    test(
      'unknown 401 never replaces a non-auth code with Kakao login instructions: $body',
      () async {
        final client = MockClient(
          (_) async => http.Response(jsonEncode(body), 401),
        );
        addTearDown(client.close);
        final api = CommunityAccountClient(
          supabaseUrl: 'https://fixture.test',
          publishableKey: 'fixture',
          client: client,
        );
        await expectLater(
          api.status(accessToken: 'fixture'),
          throwsA(
            isA<CommunityAccountError>()
                .having(
                  (e) => e.message,
                  'Korean generic fallback',
                  isNot(kakaoSignInRequiredMessage),
                )
                .having(
                  (e) => RegExp(r'[A-Za-z]').hasMatch(e.message),
                  'no server English',
                  false,
                ),
          ),
        );
      },
    );
  }

  test(
    'unknown code, with or without server text, uses one Korean fallback',
    () {
      expect(serverErrorMessage('new_code'), serverRequestFailedMessage);
      expect(
        serverResponseMessage({
          'error': {'code': 'new_code', 'message': 'Unexpected failure'},
        }, fallback: '처리하지 못했어요.'),
        '처리하지 못했어요.',
      );
      expect(
        serverResponseMessage({
          'code': 'busy',
          'message': '서버가 준 다른 안내',
        }, fallback: '기본 안내'),
        expected['busy'],
      );
    },
  );

  test(
    'free-form remote text keeps Korean and replaces English, mixed diagnostics and malformed values',
    () {
      for (final value in [
        'Too many requests.',
        '작업 오류: Internal server error',
        '<html>Error</html>',
        42,
        null,
      ]) {
        expect(koreanServerText(value, fallback: '다시 시도해 주세요.'), '다시 시도해 주세요.');
      }
      expect(
        koreanServerText('점검 중이에요. 10분 뒤 다시 확인해 주세요.', fallback: '기본 안내'),
        '점검 중이에요. 10분 뒤 다시 확인해 주세요.',
      );
    },
  );
  test('every ingest error code has an app-owned Korean message', () {
    for (final code in const [
      'official_account_mismatch',
      'method_not_allowed',
      'unsupported_media_type',
      'payload_too_large',
      'invalid_request',
      'schema_invalid',
      'raw_hash_mismatch',
      'raw_invalid',
      'raw_reporter_keys_present',
      'supplement_invalid',
      'supplement_hash_mismatch',
      'client_observation_hash_mismatch',
      'client_upgrade_required',
      'payload_hash_mismatch',
      'event_type_mismatch',
      'auth_required',
      'kakao_required',
      'session_revoked',
      'consent_missing',
      'consent_revoked',
      'consent_outdated',
      'consent_grant_unknown',
      'connection_unknown',
      'connection_revoked',
      'connection_suspended',
      'connection_session_mismatch',
      'connection_mode_mismatch',
      'writer_superseded',
      'contributor_suspended',
      'rate_limited',
      'busy',
      'server_error',
      'service_unavailable',
      'maintenance',
    ]) {
      final message = serverErrorMessage(code, fallback: 'UNMAPPED');
      expect(message, isNot('UNMAPPED'), reason: code);
      expect(RegExp(r'[A-Za-z]').hasMatch(message), isFalse, reason: code);
    }
  });

  // 검수 7회차 P3: 공유 다시 시작 안내가 막힌 이유로 보이는 게이트 상태도 할 일이 보이는
  // 쉬운 안내를 갖는다(기본 문구로 이유 없이 나오지 않게).
  test('gate states shown as a sharing-recovery block have app-owned messages', () {
    for (final code in const [
      'verification_required',
      'kakao_reauth_required',
      'session_unreadable',
      'suspended',
      'revoke_pending',
      'sharing_unselected',
      'connection_superseded',
      'reconnect_preparation_failed',
      'update_required',
    ]) {
      final message = serverErrorMessage(code, fallback: 'UNMAPPED');
      expect(message, isNot('UNMAPPED'), reason: code);
      expect(RegExp(r'[A-Za-z]').hasMatch(message), isFalse, reason: code);
    }
  });

  test(
    'legacy response text rejects malformed JSON and maps nested codes first',
    () {
      expect(
        serverResponseMessage(
          '<html>Server error</html>',
          fallback: '다시 확인해 주세요.',
        ),
        '다시 확인해 주세요.',
      );
      expect(
        serverResponseMessage(
          '{"detail":{"code":"busy","message":"Other wording"}}',
          fallback: '기본 안내',
        ),
        expected['busy'],
      );
    },
  );
  test('report identifiers remain visible in Korean progress', () {
    expect(koreanServerText('DB 최적화 중이에요.', fallback: '기본 안내'), 'DB 최적화 중이에요.');
    expect(
      koreanServerText('[1/3] SPP-1 조회', fallback: '기본 안내'),
      '[1/3] SPP-1 조회',
    );
    expect(
      koreanServerText('SPP-1 오류: Internal failure', fallback: '기본 안내'),
      '기본 안내',
    );
  });
  test(
    'plain Korean markup and diagnostic identifiers stay visible, English prose does not',
    () {
      for (final value in [
        '<b>점검</b> 안내',
        '<i>저장 공간</i>',
        '오류로 멈춤(StateError)',
        'DB 최적화 시작(대상 1건, 파서 mobile-parser-13)',
      ]) {
        expect(koreanServerText(value, fallback: '기본 안내'), value);
      }
      expect(
        koreanServerText('<b>Service is busy</b> 안내', fallback: '기본 안내'),
        '기본 안내',
      );
      expect(
        koreanServerText('오류(Internal server error)', fallback: '기본 안내'),
        '기본 안내',
      );
    },
  );
  test('English hidden in a tag attribute is still rejected', () {
    expect(
      koreanServerText('<b title="Service is busy">점검</b>', fallback: '기본 안내'),
      '기본 안내',
    );
  });
  for (final body in ['', '{}', '{"message":"Invalid JWT"}', '{"error":{"code":"server_error","message":"Invalid JWT"}}']) {
    test('unclassified 401 gives login guidance and keeps classification: $body', () async {
      final client = MockClient((_) async => http.Response(body, 401));
      addTearDown(client.close);
      final api = CommunityAccountClient(supabaseUrl: 'https://fixture.test', publishableKey: 'fixture', client: client);
      final classified = classifyAccountResponse(401, body, const {});
      await expectLater(api.status(accessToken: 'fixture'), throwsA(isA<CommunityAccountError>()
        .having((e) => e.message, 'message', kakaoSignInRequiredMessage)
        .having((e) => e.code, 'code', 'server_error')
        .having((e) => e.httpStatus, 'status', 401)
        .having((e) => e.transient, 'transient', classified.transient)
        .having((e) => e.retryAfterSeconds, 'retryAfter', classified.retryAfterSeconds)));
    });
  }

}
