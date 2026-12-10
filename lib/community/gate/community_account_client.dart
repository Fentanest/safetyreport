import '../attestation/attestation_issue.dart' show publicAttestationReason;
import '../attestation/session_contract.dart' show parseWriterTargetToken;
import '../diagnostics/runtime_diagnostics.dart';
import 'status_read_cache.dart';
import '../client_notice.dart';
import '../../services/server_error_message.dart';
import '../ownership/common_status.dart';
import '../ownership/support_summary.dart';
import '../ownership/upload_gate.dart';
import '../community_store.dart' show newUuidV4;
import '../campaign/control/control_v2_codec.dart';
import '../ownership/admission.dart' show AccountUploadControl;
import '../v3/capability.dart';
import '../reconfirmation/reconfirmation_record.dart' show reconfirmationUtc;
import '../update_requirement.dart';
import '../v3/normal_observation.dart' show normalContributor;
import 'dart:async';
import 'dart:io' show IOException;
import 'dart:math' show max;
import '../cloud_availability.dart' show retryAfter;
import '../v3/client.dart' show V3Failure;
import '../ownership/egress_http.dart';
import '../ownership/send_coordinator.dart';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, visibleForTesting;
import 'package:http/http.dart' as http;

import '../../services/app_version.dart';
import 'account_change_contract.dart';
import 'community_client_rules.dart';
import 'gate_state.dart' show communityGateFreshMaxAge, hasCurrentConsent;
import 'kakao_unlink_signal.dart';

part 'account_change_http.dart';
part 'reconfirmation_status.dart';

/// `community-account` 함수 REST 클라이언트 (`contracts/community-ingest/account-api.md`).
///
/// 헤더: `apikey: <publishable key>`, `Authorization: Bearer <사용자 access token>`.
/// 본문 `{"protocol":1, …}`, 30초 타임아웃. 네트워크·형식 오류는 [CommunityAccountError] 로.
/// 테스트는 `http.Client` 가짜를 주입한다.
class CommunityAccountClient {
  CommunityAccountClient({
    required this.supabaseUrl,
    required this.publishableKey,
    http.Client? client,
    this.timeout = const Duration(seconds: 30),
    this.preSubmitTimeout,
    this.onActualRequest,
    this.statusReads,
  }) : _client = client;

  final StatusReadCache? statusReads;
  final String supabaseUrl;
  final String publishableKey;
  final http.Client? _client;
  final Duration timeout;
  final Duration? preSubmitTimeout;

  /// Observe the original full HTTP/CloudHttpClient Future before a caller's
  /// timeout wrapper. An admitted owner can join it after closing transport.
  final void Function(Future<http.Response> actual)? onActualRequest;

  /// 버전 헤더 값 형식(account-api.md·CLIENT-RULES 6-3). 맞지 않으면 헤더를 붙이지 않는다.
  static final _versionHeaderPattern = RegExp(r'^[0-9][0-9A-Za-z.+_-]{0,39}$');

  /// 시험에서 내 버전을 바꾼다(null 이면 진입점이 읽어 둔 [AppVersion.value]).
  @visibleForTesting
  static String? versionForTest;

  static Future<String?> _appVersion() async =>
      versionForTest ?? AppVersion.value;

  /// `X-Client-App`: `mobile/android` · `mobile/ios`.
  static String get clientApp => defaultTargetPlatform == TargetPlatform.iOS
      ? 'mobile/ios'
      : 'mobile/android';

  /// community-account 의 **모든 요청**에 붙이는 버전 헤더(서버 기록용, 6-3). 버전을 모르면 빈 맵.
  static Future<Map<String, String>> versionHeaders() async {
    final version = await _appVersion();
    if (version == null || !_versionHeaderPattern.hasMatch(version)) {
      return const {};
    }
    return {'X-Client-Version': version, 'X-Client-App': clientApp};
  }

  Future<CommunityBindingCheck> bindingCheck({
    required String accessToken,
    required String datasetKey,
    String? expectedBindingRevision,
  }) async {
    Future<CommunityBindingCheck> check(int protocol) async {
      final result = await _post(
        'binding-check',
        {
          'protocol': protocol,
          'dataset_key': datasetKey,
          'expected_binding_revision': ?expectedBindingRevision,
        },
        accessToken,
      );
      return CommunityBindingCheck.parse(
        result,
        rechecking: expectedBindingRevision != null,
        protocol: protocol,
      );
    }

    try {
      return await check(2);
    } on CommunityAccountError catch (error) {
      if (error.code != 'unsupported_protocol' || error.httpStatus != 400) {
        rethrow;
      }
      return check(1);
    }
  }

  Future<CommunityAccountStatus> status({
    required String accessToken,
    String? connectionId,
    void Function()? onSubmitted,
    bool liveConnectionProof = false,
    bool bypassCache = false,
    DateTime Function()? now,
    void Function(DateTime)? onReceived,
  }) async {
    final clock = now ?? DateTime.now;
    final uncached = liveConnectionProof || bypassCache;
    var submitted = false;
    var fresh200 = false;
    Future<Map<String, Object?>> load() => _post(
      'status',
      {
        if (connectionId != null && connectionId.isNotEmpty)
          'connection_id': connectionId,
      },
      accessToken,
      onSubmitted: () {
        submitted = true;
        onSubmitted?.call();
      },
      onResponse: (response) {
        if (uncached || statusReads == null) onReceived?.call(clock());
        final age = response.headers['age'];
        fresh200 = response.statusCode == 200 && (age == null || age == '0');
      },
      extraHeaders: uncached
          ? const {'Cache-Control': 'no-cache, no-store'}
          : const {},
      followRedirects: !uncached,
    );
    final Map<String, Object?> json;
    try {
      json = statusReads == null || uncached
          ? await load()
          : await statusReads!.read(
              origin: supabaseUrl,
              publicKey: publishableKey,
              token: accessToken,
              connection: connectionId,
              onReceived: onReceived,
              load: () async {
                try {
                  return await load();
                } on CommunityAccountError catch (e) {
                  throw StatusReadError(
                    e,
                    e.code,
                    e.httpStatus,
                    e.transient,
                    e.retryAfterSeconds == null
                        ? null
                        : Duration(
                            milliseconds: (e.retryAfterSeconds! * 1000).ceil(),
                          ),
                  );
                }
              },
            );
    } on StatusReadError catch (e) {
      if (e.source is CommunityAccountError) throw e.source;
      throw CommunityAccountError(
        code: e.code,
        message: serverErrorMessage(e.code),
        httpStatus: e.status,
        transient: e.retryable,
        retryAfterSeconds: e.wait == null
            ? null
            : e.wait!.inMilliseconds / 1000,
      );
    }
    statusReads?.observeControl(json);
    final parsed = CommunityAccountStatus.parse(json);
    if (!uncached) return parsed;
    if (!submitted ||
        !fresh200 ||
        (liveConnectionProof &&
            (connectionId == null || connectionId.isEmpty))) {
      throw const CommunityAccountError(
        code: 'invalid_response',
        message: '서버 연결을 확인하지 못했어요.',
      );
    }
    // Session issuance must not read a warm verdict from before this proof.
    statusReads?.invalidate();
    return liveConnectionProof
        ? CommunityAccountStatus._scoped(parsed.raw, connectionId)
        : parsed;
  }

  /// Authenticated own status v2 (server contract 1ab14247). One page; the
  /// collector pages a complete snapshot. `ready:false` returns null.
  Future<OwnershipStatusPage?> ownershipStatusPage({
    required String accessToken,
    required String? snapshotRevision,
    required String? afterExclusionId,
    required String? afterReuploadId,
    int limit = 100,
  }) async {
    try {
      final value =
          await _postAbsolute('community-ingest-v3/ownership-status', {
            'protocol': 3,
            'request_id': newUuidV4(),
            'snapshot_revision': snapshotRevision,
            'after_exclusion_id': afterExclusionId,
            'limit': limit,
            'after_reupload_id': afterReuploadId,
          }, accessToken);
      return OwnershipStatusPage.parse(value);
    } on CommunityAccountError catch (e) {
      if (e.code == 'ownership_snapshot_changed') {
        throw const OwnershipSnapshotChanged();
      }
      rethrow;
    }
  }

  Future<OwnershipSnapshot?> ownershipSnapshot({required String accessToken}) =>
      OwnershipSnapshotCollector(
        ({
          required snapshotRevision,
          required afterExclusionId,
          required afterReuploadId,
        }) => ownershipStatusPage(
          accessToken: accessToken,
          snapshotRevision: snapshotRevision,
          afterExclusionId: afterExclusionId,
          afterReuploadId: afterReuploadId,
        ),
      ).collect();

  Future<OwnershipSupportResponse> ownershipSupportSummary({
    required String accessToken,
    required String inquiryId,
    required String appVersion,
    bool includeEvidence = true,
  }) async {
    if (!AccountUploadControl.inquiryPattern.hasMatch(inquiryId) ||
        !ownershipVersion(appVersion)) {
      throw const FormatException('ownership_summary_invalid');
    }
    final value = await _postAbsolute(
      'community-ingest-v3/ownership-support-summary',
      {
        'protocol': 3,
        'request_id': newUuidV4(),
        'inquiry_id': inquiryId,
        'app_version': appVersion,
        'include_evidence': includeEvidence,
      },
      accessToken,
      maxResponseBytes: ownershipSummaryMaxBytes,
    );
    return OwnershipSupportResponse.parse(
      value,
      inquiryId: inquiryId,
      appVersion: appVersion,
    );
  }

  /// 지금 필수 동의 정책(버전·해시·본문, 계약 account-api.md `policy`, 2026-09-27).
  /// 동의문은 앱에 넣어 두지 않고 중앙에서 받는다. 본문의 sha256(UTF-8)이 해시와 같을 때만 돌려준다 — 보여 줄 본문 = 동의할 해시.
  Future<CommunityPolicy> policy({required String accessToken}) async {
    final json = await _post('policy', const {}, accessToken);
    final p = json['policy'];
    if (p is Map) {
      final version = p['version'];
      final hash = p['consent_text_sha256'];
      final text = p['consent_text'];
      if (version is String &&
          hash is String &&
          text is String &&
          sha256.convert(utf8.encode(text)).toString() == hash) {
        return CommunityPolicy(
          version: version,
          consentTextSha256: hash,
          consentText: text,
        );
      }
    }
    throw const CommunityAccountError(
      code: 'policy_invalid',
      message: '동의 문서를 불러오지 못했어요. 잠시 뒤 다시 시도해 주세요.',
    );
  }

  Future<CommunityConsentResult> consent({
    required String accessToken,
    required String policyVersion,
    required String consentTextSha256,
    required String via,
    String? proofId,
  }) async {
    final json = await _post('consent', {
      if (proofId != null) 'protocol': 3,
      'proof_id': ?proofId,
      'policy_version': policyVersion,
      'consent_text_sha256': consentTextSha256,
      'via': via,
      'accepted': true,
    }, accessToken);
    return CommunityConsentResult.parse(json);
  }

  Future<CommunityRevokeResult> revokeConsent({
    required String accessToken,
    required String grantId,
  }) async {
    final json = await _post('consent-revoke', {
      'grant_id': grantId,
    }, accessToken);
    return CommunityRevokeResult.parse(json);
  }

  Future<CommunityConnectionResult> registerConnection({
    required String accessToken,
    required String sourceMode,
    required String platform,
    required String deviceLabel,
    required String datasetKey,
    required String connectionSecret,
    bool takeover = false,
    String? proofId,
    String? attemptId,
    String? expectedWriterToken,
    Future<bool> Function()? current,
    void Function()? onSubmitted,
  }) async {
    if (takeover
        ? proofId == null ||
              proofId.isEmpty ||
              attemptId == null ||
              attemptId.isEmpty ||
              parseWriterTargetToken(expectedWriterToken) == null
        : proofId != null || attemptId != null || expectedWriterToken != null) {
      throw ArgumentError('Invalid takeover registration fields');
    }
    final json = await _post(
      'connections',
      {
        if (takeover) 'protocol': 3,
        'source_app': 'safetyreport-mobile',
        'source_mode': sourceMode,
        'platform': platform,
        'device_label': deviceLabel,
        'dataset_key': datasetKey,
        'connection_secret': connectionSecret,
        'takeover': takeover,
        if (takeover) ...{
          'proof_id': proofId,
          'attempt_id': attemptId,
          'expected_writer_token': expectedWriterToken,
        },
      },
      accessToken,
      current: current,
      onSubmitted: onSubmitted,
      followRedirects: !takeover,
    );
    if (takeover &&
        (json['protocol'] is! int ||
            json['protocol'] != 3 ||
            json['writer_epoch'] is! int ||
            (json['writer_epoch'] as int) < 1 ||
            json['connection_id'] == '')) {
      throw const CommunityAccountError(
        code: 'invalid_response',
        message: '공유를 옮겼는지 아직 확인하지 못했어요.',
      );
    }
    return CommunityConnectionResult.parse(json);
  }

  Future<CommunityConnectionResult> rebindConnection({
    required String accessToken,
    required String connectionId,
    required String connectionSecret,
  }) async {
    final json = await _post('connections-rebind', {
      'connection_id': connectionId,
      'connection_secret': connectionSecret,
    }, accessToken);
    return CommunityConnectionResult.parse(json);
  }

  Future<void> revokeConnection({
    required String accessToken,
    required String connectionId,
  }) async {
    await _post('connections-revoke', {
      'connection_id': connectionId,
    }, accessToken);
  }

  // 공식 계정 변경: 공유자료 삭제와 바인딩 해제 확인을 함께 사용한다.
  Future<CommunityDeleteResult> deleteContributions({
    required String accessToken,
  }) async {
    final json = await _post('contributions-delete', {
      'confirm': 'DELETE_MY_SHARED_REPORTS',
    }, accessToken);
    return CommunityDeleteResult.parse(json);
  }

  http.Client _open() => _client ?? http.Client();

  /// D290 신호 함수에 묻는다(`community-account` 가 아닌 별도 함수, 계약은
  /// [KakaoUnlinkSignal]). [accessToken] 이 있으면 토큰 증명, 없으면 [userId] 와
  /// [connectionSecret] 의 연결 증명이다(Authorization 헤더 없음).
  ///
  /// 오류가 가는 곳:
  /// - 시간 초과, 네트워크(소켓·TLS·`http.ClientException`): 서버에 닿지 못했다 →
  ///   [KakaoUnlinkAnswer.noAnswer].
  /// - 공통 전송 경로의 거절([V3Failure]): [KakaoUnlinkCheckFault] `egressRefused`.
  /// - 그 밖(인자·등록 안 된 경로·예상 못 한 예외): [KakaoUnlinkCheckFault] `internalError`.
  /// 뒤의 둘은 "답 없음"으로 바꾸지 않고 던진다. 호출자는 기록하되 공유를 건드리지 않는다.
  Future<KakaoUnlinkReply> kakaoUnlinkCheck({
    String? accessToken,
    String? userId,
    String? connectionSecret,
  }) async {
    if ((accessToken == null) == (userId == null || connectionSecret == null)) {
      throw const KakaoUnlinkCheckFault('internalError', detail: 'proof');
    }
    final owned = _open();
    try {
      final res = await sendViaEgress(
        sink: owned,
        origin: supabaseUrl,
        publicKey: publishableKey,
        accessToken: accessToken,
        timeout: timeout,
        preSubmitTimeout: preSubmitTimeout,
        packet: FrozenPacket(
          kind: EgressKind.authPrep,
          route: KakaoUnlinkSignal.route,
          body: accessToken != null
              ? KakaoUnlinkSignal.tokenBody
              : KakaoUnlinkSignal.connectionBody(
                  userId: userId!,
                  connectionSecret: connectionSecret!,
                ),
          jsonEncoding: true,
          anonymous: accessToken == null,
        ),
      );
      final text = utf8.decode(res.bodyBytes, allowMalformed: true);
      return KakaoUnlinkReply(
        KakaoUnlinkSignal.classify(res.statusCode, text),
        retryAfterSeconds: KakaoUnlinkSignal.carriesOwnWait(res.statusCode, text)
            ? retryAfter(res.headers['retry-after'], DateTime.now())
            : null,
      );
    } on TimeoutException {
      return const KakaoUnlinkReply(KakaoUnlinkAnswer.noAnswer);
    } on IOException {
      return const KakaoUnlinkReply(KakaoUnlinkAnswer.noAnswer);
    } on http.ClientException {
      return const KakaoUnlinkReply(KakaoUnlinkAnswer.noAnswer);
    } on V3Failure catch (refused) {
      throw KakaoUnlinkCheckFault('egressRefused', detail: refused.code);
    } catch (error) {
      throw KakaoUnlinkCheckFault(
        'internalError',
        detail: error.runtimeType.toString(),
      );
    } finally {
      if (_client == null) owned.close();
    }
  }

  Future<Map<String, Object?>> _post(
    String action,
    Map<String, Object?> body,
    String accessToken, {
    void Function()? onSubmitted,
    void Function(http.Response)? onResponse,
    Future<bool> Function()? current,
    Map<String, String> extraHeaders = const {},
    bool followRedirects = true,
  }) => _postAbsolute(
    'community-account/$action',
    {'protocol': 1, ...body},
    accessToken,
    onSubmitted: onSubmitted,
    onResponse: onResponse,
    current: current,
    extraHeaders: extraHeaders,
    followRedirects: followRedirects,
  );

  Future<Map<String, Object?>> _postAbsolute(
    String route,
    Map<String, Object?> body,
    String accessToken, {
    int? maxResponseBytes,
    void Function()? onSubmitted,
    void Function(http.Response)? onResponse,
    Future<bool> Function()? current,
    Map<String, String> extraHeaders = const {},
    bool followRedirects = true,
  }) async {
    final changesStatus = StatusReadCache.changesStatus(route);
    final statusRead = route == 'community-account/status';
    var statusSubmitted = false;
    if (changesStatus) statusReads?.invalidate();
    final version = await versionHeaders();
    final owned = _open();
    try {
      // Ownership egress is the only sink; HEAD's actual-request hook keeps
      // observing the real in-flight Future (completion tracking, D77/M6).
      final res = await sendViaEgress(
        sink: owned,
        origin: supabaseUrl,
        publicKey: publishableKey,
        accessToken: accessToken,
        packet: FrozenPacket(
          kind: RoutePolicy.classify(route) ?? (throw ArgumentError('route')),
          route: route,
          body: body,
          jsonEncoding: true,
          extraHeaders: {...version, ...extraHeaders},
          followRedirects: followRedirects,
        ),
        timeout: timeout,
        preSubmitTimeout: preSubmitTimeout,
        onActual: onActualRequest,
        onSubmitted: () {
          if (statusRead) {
            statusSubmitted = true;
            RuntimeDiagnostics.backgroundCheck('status_submitted', actualHttp: true);
          }
          onSubmitted?.call();
        },
        current: current,
      );
      if (maxResponseBytes != null && res.bodyBytes.length > maxResponseBytes) {
        throw const CommunityAccountError(
          code: 'summary_too_large',
          message: '요약 크기를 확인하지 못했어요.',
        );
      }
      if (res.statusCode == 401 || res.statusCode == 403) {
        statusReads?.invalidate();
      }
      if (statusRead) {
        RuntimeDiagnostics.backgroundCheck(
          'status_response', actualHttp: statusSubmitted,
          httpStatus: statusSubmitted ? res.statusCode : null,
        );
      }
      onResponse?.call(res);
      return _decode(
        res.statusCode,
        utf8.decode(res.bodyBytes, allowMalformed: true),
        res.headers,
        bindingRateLimited:
            route == 'community-account/binding-check' && res.statusCode == 429,
      );
    } on TimeoutException {
      if (statusRead) {
        RuntimeDiagnostics.backgroundCheck(
          'status_timeout',
          actualHttp: statusSubmitted,
        );
      }
      throw const CommunityAccountError(
        code: 'timeout',
        message: '서버 응답이 늦어요. 다시 시도해 주세요.',
        transient: true,
      );
    } on CommunityAccountError {
      rethrow;
    } catch (_) {
      throw const CommunityAccountError(
        code: 'offline',
        message: '서버에 연결할 수 없어요.',
        transient: true,
      );
    } finally {
      if (changesStatus) statusReads?.invalidate();
      if (_client == null) owned.close();
    }
  }

  /// 응답 분류는 서버·auth 와 같은 규칙(client-rules §2, [classifyAccountResponse]).
  Map<String, Object?> _decode(
    int statusCode,
    String body,
    Map<String, String> headers, {
    required bool bindingRateLimited,
  }) {
    final result = classifyAccountResponse(statusCode, body, headers);
    if (result.success) return result.data!;
    double? headerWait;
    if (bindingRateLimited) {
      for (final entry in headers.entries) {
        if (entry.key.toLowerCase() == 'retry-after') {
          headerWait = retryAfter(entry.value, DateTime.now());
          break;
        }
      }
    }
    throw CommunityAccountError(
      code: result.code!,
      message: statusCode == 401 && result.code == 'server_error'
          ? kakaoSignInRequiredMessage
          : serverErrorMessage(result.code),
      httpStatus: statusCode,
      extra: {
        ...result.extra,
        if (result.code == 'attestation_failed' ||
            result.code == 'attestation_unavailable')
          'reason_code': ?publicAttestationReason(_reasonCode(body)),
      },
      transient: result.transient,
      retryAfterSeconds: headerWait == null
          ? result.retryAfterSeconds
          : max(headerWait, result.retryAfterSeconds ?? 0),
    );
  }
}

Object? _reasonCode(String body) {
  final json = jsonDecode(body) as Map;
  final error = json['error'] as Map;
  return error['reason_code'];
}

String? officialAccountErrorMessage(String code) => switch (code) {
  'official_account_mismatch' ||
  'official_account_taken' => serverErrorMessage(code),
  _ => null,
};

class CommunityAccountError implements Exception {
  final String code;
  final String message;
  final int? httpStatus;

  /// `writer_conflict` 의 `active_writer`(device_label·platform·source_app·created_at) 등 표시용 부가 정보.
  final Map<String, Object?> extra;

  /// 일시 오류(네트워크·시간 초과·바쁨·요청 과다 등, client-rules §2). 아니면 게이트를 무효화한다.
  final bool transient;
  final double? retryAfterSeconds;
  const CommunityAccountError({
    required this.code,
    required this.message,
    this.httpStatus,
    this.extra = const {},
    this.transient = false,
    this.retryAfterSeconds,
  });

  // A failed service request must never become an account/consent verdict.
  bool get serviceUnavailable =>
      transient ||
      httpStatus == 429 ||
      httpStatus == 408 ||
      (httpStatus != null && httpStatus! >= 500);

  String? get activeWriterTargetToken =>
      _activeWriterToken(extra['active_writer']);

  bool get isAuth => code == 'auth_required' || httpStatus == 401;
  bool get isForbidden =>
      code == 'kakao_required' ||
      code == 'consent_required' ||
      code == 'contributor_suspended' ||
      httpStatus == 403;

  @override
  String toString() => 'CommunityAccountError($code): $message';
}

enum CommunityBindingState {
  mine, unbound, other, accountBoundElsewhere,
  confirmed, wrongAccount, bindingChanged,
}

/// Only validated protocol fields are passed to the recovery flow or UI.
final class CommunityBindingCheck {
  const CommunityBindingCheck._(
    this.state, this.raw, {this.maskedNickname, this.maskedEmail}
  );

  final CommunityBindingState state;
  final Map<String, Object?> raw;
  final String? maskedNickname, maskedEmail;

  static final _revision = RegExp(
    r'^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$',
  );
  static final _nickname = RegExp(r'^(?:[\p{L}\p{N}\p{S}])?\*\*$', unicode: true);
  static final _email = RegExp(r'^(?:[A-Za-z0-9])?\*\*@\*\*\*$');
  static final _emailV2 = RegExp(
    r'^(?:\*{3}|[A-Za-z0-9][A-Za-z0-9._+%-]{1,2}\*{3})'
    r'@(?:\*{3}|[A-Za-z0-9]\*{3})\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$',
  );

  static CommunityBindingCheck parse(
    Map<String, Object?> body, {
    required bool rechecking,
    required int protocol,
  }) {
    const invalid = CommunityAccountError(
      code: 'binding_check_invalid',
      message: '연결 정보를 확인하지 못했어요. 다시 시도해 주세요.',
    );
    if ((protocol != 1 && protocol != 2) ||
        body['protocol'] is! int ||
        body['protocol'] != protocol) {
      throw invalid;
    }
    final state = switch (body['state']) {
      'mine' when !rechecking => CommunityBindingState.mine,
      'unbound' when !rechecking => CommunityBindingState.unbound,
      'account_bound_elsewhere' when !rechecking => CommunityBindingState.accountBoundElsewhere,
      'other' when !rechecking => CommunityBindingState.other,
      'confirmed' when rechecking => CommunityBindingState.confirmed,
      'wrong_account' when rechecking => CommunityBindingState.wrongAccount,
      'binding_changed' when rechecking => CommunityBindingState.bindingChanged,
      _ => throw invalid,
    };
    if (state != CommunityBindingState.other) {
      if (body.length != 2) throw invalid;
      return CommunityBindingCheck._(state, Map.unmodifiable(body));
    }
    final revision = body['binding_revision'];
    final hint = body['hint'];
    if (body.length != 4 ||
        revision is! String ||
        !_revision.hasMatch(revision) ||
        hint is! Map ||
        !hint.containsKey('email_masked') ||
        (protocol == 2
            ? hint.length != 1
            : hint.length != 2 || !hint.containsKey('nickname_masked'))) {
      throw invalid;
    }
    final nickname = hint['nickname_masked'];
    final email = hint['email_masked'];
    final emailPattern = protocol == 2 ? _emailV2 : _email;
    if ((nickname != null &&
            (nickname is! String || !_nickname.hasMatch(nickname))) ||
        (email != null && (email is! String || !emailPattern.hasMatch(email)))) {
      throw invalid;
    }
    return CommunityBindingCheck._(
      state,
      Map.unmodifiable({
        'protocol': protocol,
        'state': 'other',
        'binding_revision': revision,
        'hint': Map.unmodifiable(hint),
      }),
      maskedNickname: nickname as String?,
      maskedEmail: email as String?,
    );
  }
}

String? _activeWriterToken(Object? writer) =>
    writer is Map ? parseWriterTargetToken(writer['target_token']) : null;

/// status 응답 읽기 전용 보기. 게이트 판정은 [evaluateGate] 가 `toGateInput()` 으로 한다.
class CommunityAccountStatus {
  CommunityAccountStatus(this.raw) : _requestedConnection = null;
  CommunityAccountStatus._scoped(this.raw, this._requestedConnection);

  final String? _requestedConnection;

  /// Writer evidence must come from a fresh status POST scoped to this exact
  /// saved connection. A cached or unscoped response is only display data.
  bool confirmsActiveWriter({
    required Object? connectionId,
    required Object? dataset,
    required Object? writerEpoch,
    required Object? ownerFingerprint,
    required Object? consentGrant,
    required Object? policyVersion,
    required Object? policyHash,
  }) {
    final conn = connection;
    return connectionId is String &&
        connectionId.isNotEmpty &&
        _requestedConnection == connectionId &&
        conn != null &&
        conn['status'] == 'active' &&
        conn['bound_to_current_session'] == true &&
        (!conn.containsKey('connection_id') ||
            conn['connection_id'] == connectionId) &&
        dataset is String &&
        dataset.isNotEmpty &&
        writerEpoch is int &&
        writerEpoch > 0 &&
        ownerFingerprint is String &&
        ownerFingerprint.isNotEmpty &&
        fingerprint == ownerFingerprint &&
        officialDatasetKey == dataset &&
        (!conn.containsKey('dataset_key') || conn['dataset_key'] == dataset) &&
        conn['writer_epoch'] == writerEpoch &&
        consentGrant is String &&
        consentGrant.isNotEmpty &&
        consentGrantId == consentGrant &&
        hasCurrentConsent(raw) &&
        consentPolicyVersion == policyVersion &&
        grantConsentTextSha256 == policyHash;
  }

  final Map<String, Object?> raw;

  Map<String, Object?>? _map(String key) {
    final v = raw[key];
    return v is Map ? v.cast<String, Object?>() : null;
  }

  bool get kakao => _map('gate')?['kakao'] == true;
  String? get consentState => _map('consent')?['state'] as String?;
  String? get consentGrantId => _map('consent')?['grant_id'] as String?;
  String? get consentPolicyVersion =>
      _map('consent')?['policy_version'] as String?;
  String? get contributorStatus => _map('contributor')?['status'] as String?;
  String get requiredPolicyVersion =>
      (_map('policy')?['required_version'] as String?) ?? '';

  /// 중앙의 지금 정책 동의문 해시.
  String get consentTextSha256 =>
      (_map('policy')?['consent_text_sha256'] as String?) ?? '';

  /// 내 grant 가 동의한 동의문 해시(업로드 context 에 기록).
  String? get grantConsentTextSha256 =>
      _map('consent')?['consent_text_sha256'] as String?;
  String? get fingerprint => _map('account')?['fingerprint'] as String?;
  String? get displayName => _map('account')?['display_name'] as String?;

  /// 필드가 없는 구서버는 대조만 생략한다. 필드가 있는데 형식이 틀리면 차단한다.
  bool get hasOfficialAccount => raw.containsKey('official_account');
  bool get officialAccountValid {
    final value = raw['official_account'];
    if (value is! Map || !value.containsKey('dataset_key')) return false;
    final key = value['dataset_key'];
    return key == null ||
        (key is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(key));
  }

  String? get officialDatasetKey => officialAccountValid
      ? (raw['official_account'] as Map)['dataset_key'] as String?
      : null;

  Map<String, Object?>? get activeWriter => _map('active_writer');
  String? get activeWriterTargetToken => _activeWriterToken(activeWriter);

  Map<String, Object?>? get connection => _map('connection');

  bool get writerWasSuperseded {
    final reasons = _map('gate')?['reasons'];
    return connection?['status'] == 'superseded' ||
        (reasons is List && reasons.contains('writer_superseded'));
  }

  Map<String, Object?> toGateInput() => {
    'gate': {'kakao': kakao},
    'contributor': {'status': contributorStatus},
    'consent': {
      'state': consentState,
      'policy_version': consentPolicyVersion,
      'consent_text_sha256': grantConsentTextSha256,
    },
    'policy': {
      'required_version': requiredPolicyVersion,
      'consent_text_sha256': consentTextSha256,
    },
  };

  /// 게이트 관련 필드를 정해진 형으로 맞춘 뒤 보관한다(client-rules §1, 서버 normalize_status 와 같음).
  static CommunityAccountStatus parse(Map<String, Object?> json) =>
      CommunityAccountStatus(normalizeAccountStatus(json)!);
}

/// 중앙이 내려준 지금 필수 동의 정책(본문 해시 확인 뒤).
class CommunityPolicy {
  const CommunityPolicy({
    required this.version,
    required this.consentTextSha256,
    required this.consentText,
  });

  final String version;
  final String consentTextSha256;
  final String consentText;
}

class CommunityConsentResult {
  final String grantId;
  final String policyVersion;
  final String? grantedAt;
  final bool created;
  const CommunityConsentResult({
    required this.grantId,
    required this.policyVersion,
    this.grantedAt,
    this.created = true,
  });

  static CommunityConsentResult parse(Map<String, Object?> json) {
    final grant = json['grant_id'];
    final version = json['policy_version'];
    if (grant is! String || version is! String) {
      throw const CommunityAccountError(
        code: 'invalid_response',
        message: '서버 응답을 읽지 못했어요.',
      );
    }
    return CommunityConsentResult(
      grantId: grant,
      policyVersion: version,
      grantedAt: json['granted_at'] as String?,
      created: json['created'] != false,
    );
  }
}

class CommunityRevokeResult {
  final String grantId;
  final bool revoked;
  final bool lineageActive;
  const CommunityRevokeResult({
    required this.grantId,
    required this.revoked,
    required this.lineageActive,
  });

  static CommunityRevokeResult parse(Map<String, Object?> json) =>
      CommunityRevokeResult(
        grantId: (json['grant_id'] as String?) ?? '',
        revoked: json['revoked'] == true,
        lineageActive: json['lineage_active'] != false,
      );
}

class CommunityConnectionResult {
  final String connectionId;
  final int writerEpoch;
  final bool supersededPrevious;
  final int? lastAcceptedRevision;
  const CommunityConnectionResult({
    required this.connectionId,
    required this.writerEpoch,
    this.supersededPrevious = false,
    this.lastAcceptedRevision,
  });

  static CommunityConnectionResult parse(Map<String, Object?> json) {
    final id = json['connection_id'];
    if (id is! String) {
      throw const CommunityAccountError(
        code: 'invalid_response',
        message: '서버 응답을 읽지 못했어요.',
      );
    }
    return CommunityConnectionResult(
      connectionId: id,
      writerEpoch: (json['writer_epoch'] as num?)?.toInt() ?? 0,
      supersededPrevious: json['superseded_previous'] == true,
      lastAcceptedRevision: (json['last_accepted_revision'] as num?)?.toInt(),
    );
  }
}

class CommunityDeleteResult {
  final String deletionId;
  final bool officialAccountReleased;
  final List<Object?> revokedConnections;
  const CommunityDeleteResult({
    required this.deletionId,
    this.officialAccountReleased = false,
    this.revokedConnections = const [],
  });

  static CommunityDeleteResult parse(Map<String, Object?> json) =>
      CommunityDeleteResult(
        deletionId: (json['deletion_id'] as String?) ?? '',
        officialAccountReleased: json['official_account_released'] == true,
        revokedConnections: json['revoked_connections'] is List
            ? List<Object?>.from(json['revoked_connections'] as List)
            : const [],
      );
}
