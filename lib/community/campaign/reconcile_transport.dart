// M1d reconcile HTTP 경계 (설계 v4 A.1 단계 0).
//
// 인터페이스를 따로 둔다(M1c의 CampaignTransport를 수정하지 않는다). 실제
// 전송은 [V3Api](route·JWT·timeout·응답 크기 검증)가 맡고, 이 파일은 결과를
// 단계 0 입력으로 정규화한다.
library;

import '../v3/client.dart' show V3Api, V3Failure;
import '../attestation/upload_session_cache.dart';

abstract class ReconcileTransport {
  /// `POST /campaign/reconcile` — reconcile 응답 모양(JSON 객체)을 돌려준다.
  /// 실패는 [V3Failure] 또는 그 밖의 예외로 던진다.
  Future<Map<String, Object?>> postReconcile(Map<String, Object?> body);
}

class V3HttpReconcileTransport implements ReconcileTransport {
  V3HttpReconcileTransport(this.api);
  final V3Api api;

  @override
  Future<Map<String, Object?>> postReconcile(Map<String, Object?> body) =>
      api.post('community-ingest-v3/campaign/reconcile', body);
}

/// 단계 0 분류 (v4 A.1 0-b~0-e + addendum v2 V2-6).
enum TransportKind {
  sessionRenewal,
  /// 2xx JSON 객체 → 단계 1로.
  ok,

  /// `campaign_not_participant` 409: 자동 재전송 0, 완료 아님.
  notParticipant,

  /// `ingest_paused`/`ingest_stopped`: 완료 아님, 카운터 0, WaitExternal.
  ingestPaused,

  /// scope/lease/epoch 불일치로 전송이 거부됨 (context_mismatch).
  lostScope,

  /// 인증·세션·정책: 기존 M1c 전이표를 따른다 → 재시도 대기.
  authWait,

  /// 연결 실패·타임아웃·비 JSON·5xx·알 수 없는 오류.
  transportWait,
}

class TransportOutcome {
  const TransportOutcome(this.kind,
      {this.response, this.retryAfter, this.code, this.httpStatus});
  final TransportKind kind;
  final Map<String, Object?>? response;
  final Duration? retryAfter;
  final String? code;

  /// 서버가 HTTP로 응답한 실패면 상태 코드. 이 경우 [retryAfter]는 **서버 지시**(run 단위
  /// 하한 `backoff`)이고, 없으면(연결 실패·예외) attempt 단위 전송 대기다.
  final int? httpStatus;
}

Future<TransportOutcome> sendClassified(
  ReconcileTransport transport,
  Map<String, Object?> body,
) async {
  try {
    final r = await transport.postReconcile(body);
    return TransportOutcome(TransportKind.ok, response: r);
  } on V3Failure catch (e) {
    if (uploadSessionRejected(e.code, status: e.httpStatus, mode: e.mode)) {
      return TransportOutcome(TransportKind.sessionRenewal, code: e.code,
        retryAfter: e.retryAfter, httpStatus: e.httpStatus);
    }
    switch (e.code) {
      case 'campaign_not_participant':
        return TransportOutcome(TransportKind.notParticipant,
            code: e.code, retryAfter: e.retryAfter, httpStatus: e.httpStatus);
      case 'ingest_paused':
      case 'ingest_stopped':
        return TransportOutcome(TransportKind.ingestPaused,
            code: e.code, retryAfter: e.retryAfter, httpStatus: e.httpStatus);
      case 'context_mismatch':
        return TransportOutcome(TransportKind.lostScope, code: e.code);
      case 'needs_auth':
      case 'session_expired':
      case 'reattest_required':
        return TransportOutcome(TransportKind.authWait,
            code: e.code, retryAfter: e.retryAfter, httpStatus: e.httpStatus);
      default:
        return TransportOutcome(TransportKind.transportWait,
            code: e.code, retryAfter: e.retryAfter, httpStatus: e.httpStatus);
    }
  } catch (_) {
    return const TransportOutcome(TransportKind.transportWait, code: 'transport');
  }
}
