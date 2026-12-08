import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:safetyreport/services/server_restore_client.dart';

const _dataset =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

ServerRestoreClient _client(MockClientHandler handler) => ServerRestoreClient(
  origin: Uri.parse('https://example.test'),
  client: MockClient(handler),
);

Map<String, Object?> _item(String id) => {
  'source_report_id': id,
  'report_number': 'SPP-$id',
  'captured_at': '2026-03-01T01:00:00.000Z',
  'raw': {
    'body': '{"result":{"C_NO":"$id"}}',
    'sha256': 'a' * 64,
    'size': 20,
    'fetched_at': '2026-03-01T01:00:05.000Z',
    'source': 'safetyreport',
  },
  'supplement': {'rating': 4},
  'supplement_sha256': 'b' * 64,
};

Map<String, Object?> _page({String? next, String token = 'rt-1'}) => {
  'protocol': 1,
  'total': 1,
  'items': [_item('1')],
  'next_cursor': next,
  'restore_token': token,
  'restore_token_expires_at': '2026-12-07T03:15:00.000Z',
  'server_time': '2026-12-07T03:00:00.000Z',
};

void main() {
  test('nonce request uses the contract route and parses the response', () async {
    late http.Request seen;
    final client = _client((request) async {
      seen = request;
      return http.Response(
        jsonEncode({
          'protocol': 1,
          'nonce': 'nonce_1234567890',
          'expires_at': '2026-12-07T03:05:00.000Z',
          'server_time': '2026-12-07T03:00:00.000Z',
        }),
        200,
      );
    });
    final nonce = await client.requestNonce();
    expect(seen.method, 'POST');
    expect(seen.url.path, '/functions/v1/community-restore/nonce');
    expect(seen.headers['Accept-Encoding'], contains('gzip'));
    expect(nonce.nonce, 'nonce_1234567890');
    expect(nonce.expiresAt.isUtc, isTrue);
  });

  test('first page uses kakao-oidc id_token and returns the server restore token', () async {
    late http.Request seen;
    final client = _client((request) async {
      seen = request;
      return http.Response(jsonEncode(_page(next: 'c1')), 200);
    });
    final page = await client.fetchPage(
      datasetKey: _dataset,
      cursor: null,
      idToken: 'id-token-1',
    );
    expect(seen.headers['Authorization'], 'Bearer id-token-1');
    expect(seen.headers['X-Restore-Auth'], 'kakao-oidc');
    final body = jsonDecode(seen.body) as Map;
    expect(body['protocol'], 1);
    expect(body['dataset_key'], _dataset);
    expect(body['cursor'], isNull);
    expect(body['page_size'], 100);
    expect(page.items.single.sourceReportId, '1');
    expect(page.nextCursor, 'c1');
    expect(page.restoreToken, 'rt-1');
  });

  test('later pages use the stateless restore token', () async {
    late http.Request seen;
    final client = _client((request) async {
      seen = request;
      return http.Response(jsonEncode(_page()), 200);
    });
    await client.fetchPage(
      datasetKey: _dataset,
      cursor: 'c1',
      restoreToken: 'rt-9',
    );
    expect(seen.headers['Authorization'], 'Bearer rt-9');
    expect(seen.headers['X-Restore-Auth'], 'restore-token');
    expect((jsonDecode(seen.body) as Map)['cursor'], 'c1');
  });

  test('a re-login can send the id token with a cursor', () async {
    late http.Request seen;
    final client = _client((request) async {
      seen = request;
      return http.Response(jsonEncode(_page()), 200);
    });
    await client.fetchPage(
      datasetKey: _dataset,
      cursor: 'c1',
      idToken: 'id-token-2',
      forceOidc: true,
    );
    expect(seen.headers['Authorization'], 'Bearer id-token-2');
    expect(seen.headers['X-Restore-Auth'], 'kakao-oidc');
  });

  test('contract error codes keep their meaning', () async {
    Future<ServerRestoreFailure> failureFrom(int status, String code) async {
      final client = _client(
        (_) async => http.Response(jsonEncode({'error': code}), status),
      );
      try {
        await client.fetchPage(
          datasetKey: _dataset,
          cursor: null,
          idToken: 'id-token-1',
        );
        throw StateError('expected a failure');
      } on ServerRestoreFailure catch (error) {
        return error;
      }
    }

    expect(
      (await failureFrom(401, 'auth_required')).kind,
      ServerRestoreErrorKind.authRequired,
    );
    expect(
      (await failureFrom(403, 'account_unavailable')).kind,
      ServerRestoreErrorKind.accountUnavailable,
    );
    expect(
      (await failureFrom(409, 'dataset_mismatch')).kind,
      ServerRestoreErrorKind.datasetMismatch,
    );
    final purge = await failureFrom(503, 'purge_in_progress');
    expect(purge.kind, ServerRestoreErrorKind.purgeInProgress);
    expect(purge.retryable, isTrue);
    expect(purge.requiresLogin, isFalse);
    final unavailable = await failureFrom(503, 'service_unavailable');
    expect(unavailable.retryable, isTrue);
    final limited = await failureFrom(429, 'rate_limited');
    expect(limited.retryable, isTrue);
    // F8-4: 계약의 요청 오류 3종은 재시도 가능한 serviceUnavailable 로 떨어지지
    // 않고 요청 오류(invalidRequest)로 닫힌다.
    for (final code in [
      'method_not_allowed',
      'payload_too_large',
      'unsupported_media_type',
    ]) {
      final failure = await failureFrom(400, code);
      expect(failure.kind, ServerRestoreErrorKind.invalidRequest, reason: code);
      expect(failure.retryable, isFalse, reason: code);
    }
    // 오류 본문이 없어도 상태 코드로 같은 분류를 유지한다.
    for (final status in [405, 413, 415]) {
      final failure = await failureFrom(status, 'unknown');
      expect(failure.kind, ServerRestoreErrorKind.invalidRequest, reason: '$status');
      expect(failure.retryable, isFalse, reason: '$status');
    }
  });

  test('a malformed page is rejected as corrupt, not silently accepted', () async {
    final client = _client(
      (_) async => http.Response(
        jsonEncode({..._page(), 'items': [{'source_report_id': '1'}]}),
        200,
      ),
    );
    expect(
      () => client.fetchPage(
        datasetKey: _dataset,
        cursor: null,
        idToken: 'id-token-1',
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.corruptPayload,
        ),
      ),
    );
  });

  test('restore failure wording separates the first run from settings', () {
    // 첫 실행(기본)은 「건너뛰고 안전신문고에서 다시 불러올 수 있어요.」를 유지한다.
    expect(
      restoreFailureMessage(ServerRestoreErrorKind.serviceUnavailable),
      '지금은 서버에서 받아올 수 없어요. 건너뛰고 안전신문고에서 다시 불러올 수 있어요.',
    );
    expect(
      restoreFailureMessage(
        ServerRestoreErrorKind.serviceUnavailable,
        isFresh: true,
      ),
      '지금은 서버에서 받아올 수 없어요. 건너뛰고 안전신문고에서 다시 불러올 수 있어요.',
    );
    expect(
      restoreFailureMessage(ServerRestoreErrorKind.notConfigured),
      '지금은 서버 복원을 쓸 수 없어요. 건너뛰고 안전신문고에서 다시 불러올 수 있어요.',
    );
    expect(
      restoreFailureMessage(ServerRestoreErrorKind.notConfigured, isFresh: true),
      '지금은 서버 복원을 쓸 수 없어요. 건너뛰고 안전신문고에서 다시 불러올 수 있어요.',
    );

    // 설정 경로는 첫 실행 안내(건너뛰기·다시 불러오기)를 쓰지 않는다.
    final unavailable = restoreFailureMessage(
      ServerRestoreErrorKind.serviceUnavailable,
      isFresh: false,
    );
    expect(unavailable, '지금은 서버 백업을 받아올 수 없어요. 잠시 뒤 다시 시도해 주세요.');
    expect(unavailable, isNot(contains('건너뛰고')));

    final notConfigured = restoreFailureMessage(
      ServerRestoreErrorKind.notConfigured,
      isFresh: false,
    );
    expect(notConfigured, '지금은 서버 복원을 쓸 수 없어요.');
    expect(notConfigured, isNot(contains('건너뛰고')));
    expect(notConfigured, isNot(contains('PC')));
  });

  test('the unsent count failure has a plain warning without PC wording', () {
    final message = restoreFailureMessage(
      ServerRestoreErrorKind.unsentCountUnavailable,
    );
    expect(message, contains('확인할 수 없'));
    expect(message, contains('지도에 자료 공유하기'));
    expect(message, isNot(contains('공유 설정')));
    expect(message, isNot(contains('PC')));
    const failure = ServerRestoreFailure(
      ServerRestoreErrorKind.unsentCountUnavailable,
    );
    expect(failure.code, 'restore_unsent_count_unavailable');
    expect(failure.retryable, isFalse);
    expect(failure.requiresLogin, isFalse);
  });

  test('missing credentials never leave the device without a closed error', () async {
    final client = _client((_) async => http.Response('{}', 200));
    expect(
      () => client.fetchPage(datasetKey: _dataset, cursor: null),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.kakaoRequired,
        ),
      ),
    );
    expect(
      () => client.fetchPage(
        datasetKey: _dataset,
        cursor: 'c1',
      ),
      throwsA(
        isA<ServerRestoreFailure>().having(
          (e) => e.kind,
          'kind',
          ServerRestoreErrorKind.authRequired,
        ),
      ),
    );
  });
}
