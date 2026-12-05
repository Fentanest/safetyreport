import '../gate/status_read_cache.dart';
import '../auth/auth_commit_fence.dart' show AuthExecutionContext;
import '../cloud_availability.dart';
import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import '../attestation/handshake.dart';
import '../attestation/upload_session_cache.dart';
import '../upload/upload_lease.dart';
import 'persistence.dart' show SecureAttestationPending;
import 'wire.dart' show v3HashForRequest;
import 'report_state.dart' show v3ReportStateRoute;
import 'ownership_pending.dart' show v3RefusalRevision;
import '../attestation/session_contract.dart';
import '../attestation/attestation_issue.dart';
import '../ownership/upload_gate.dart';
import '../ownership/common_status.dart';
import '../ownership/send_coordinator.dart';
import '../community_store.dart' show newUuidV4;

/// Send-time budget gate: 실제 HTTP send 직전에 호출된다.
/// true를 돌려줄 때만 한 건을 소비한 것으로 치고 전송한다.
typedef V3SendGate = Future<bool> Function();

class V3Failure extends AttestationExchangeFailure
    implements RetryAfterCopyable {
  const V3Failure(
    super.code, {
    required super.retryable,
    super.mode,
    super.retryAfter,
    this.reason,
    this.httpStatus,
    this.queueHold = false,
    this.definitiveOwnershipRejection = false,
  });
  @override
  bool get rateLimited => httpStatus == 429 || super.rateLimited;
  final String? reason;
  final int? httpStatus;
  final bool queueHold;
  final bool definitiveOwnershipRejection;

  /// Widens only the wait: code, reason, HTTP status and mode stay the same.
  @override
  V3Failure withRetryAfter(Duration retryAfter) => V3Failure(
    code,
    retryable: retryable,
    mode: mode,
    retryAfter: retryAfter,
    reason: reason,
    httpStatus: httpStatus,
    queueHold: queueHold,
    definitiveOwnershipRejection: definitiveOwnershipRejection,
  );
}

/// This refusal is produced synchronously before the egress sink. The caller
/// must still prove that the immutable request had no earlier attempt.
final class V3PreSubmitFailure extends V3Failure {
  const V3PreSubmitFailure(
    super.code, {
    required super.retryable,
    super.reason,
    super.queueHold,
    super.retryAfter,
  });

  @override
  V3PreSubmitFailure withRetryAfter(Duration retryAfter) =>
      V3PreSubmitFailure(
        code,
        retryable: retryable,
        reason: reason,
        queueHold: queueHold,
        retryAfter: retryAfter,
      );
}

final class V3PreSubmitRebuild extends V3PreSubmitFailure {
  const V3PreSubmitRebuild(String reason)
    : super('ownership_rebuild_required', retryable: true, reason: reason);
}

/// Created only after this transport received an HTTP response. A local gate
/// throwing the same public error code is not a server disposition.
final class V3ServerFailure extends V3Failure {
  const V3ServerFailure._(
    super.code, {
    required super.retryable,
    super.httpStatus,
    super.queueHold,
    super.definitiveOwnershipRejection,
    super.mode,
    super.reason,
    super.retryAfter,
    required this.route,
    required this.requestId,
    required this.requestDigest,
    required this.serverTrace,
    this.writeRefusal,
    this.firstSubmission = false,
    this.definitiveSchemaRejection = false,
    this.refreshRevision,
  });
  final String route;
  final String? requestId, requestDigest, serverTrace;
  final Map<String, Object?>? writeRefusal;
  final bool firstSubmission;

  /// The ordinary ingest handler rejects this envelope during schema
  /// validation, before calling the storage RPC for this submission.
  final bool definitiveSchemaRejection;
  final BigInt? refreshRevision;

  /// Keeps every field of this actual server failure; only the wait changes.
  @override
  V3ServerFailure withRetryAfter(Duration retryAfter) => V3ServerFailure._(
    code,
    retryable: retryable,
    httpStatus: httpStatus,
    queueHold: queueHold,
    definitiveOwnershipRejection: definitiveOwnershipRejection,
    mode: mode,
    reason: reason,
    retryAfter: retryAfter,
    route: route,
    requestId: requestId,
    requestDigest: requestDigest,
    serverTrace: serverTrace,
    writeRefusal: writeRefusal,
    firstSubmission: firstSubmission,
    definitiveSchemaRejection: definitiveSchemaRejection,
    refreshRevision: refreshRevision,
  );
}

abstract class V3Api {
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
  });
}

abstract interface class OwnershipAwareV3Api {
  Future<void> checkOwnership(
    Map<String, Object?> context, {
    bool refresh = true,
  });
}

/// Optional: the transport's own applied exclusion/reupload rules, from the
/// SAME owner/DB/login gate that guards its HTTP (not only a prepared unit).
abstract interface class OwnershipRulesV3Api {
  OwnershipUploadGate? get ownershipUploadGate;
  Future<OwnershipLocalRules?> localOwnershipRules();
  Future<void> refreshOwnershipRulesIfDue();

  /// D90 value for the next signed mutation: the applied complete snapshot's
  /// control revision, or null = hold (nothing applied / refresh pending).
  Future<String?> signingControlRevision();

  /// The pin of the applied view a NEW packet is prepared from (null = hold).
  Future<AppliedPin?> signingPin();

  /// Binds [stamp] to the packet with [requestId] so the final boundary
  /// compares exactly the view that packet came from.
  void notePreparation(String requestId, String stamp);
}

class V3Http
    implements
        V3Api,
        AttestationTransport,
        OwnershipAwareV3Api,
        OwnershipRulesV3Api {
  static final _normalCloudRole = Object();
  static final _ingestAttempt = Object();
  static final _networkCheckpoint = Object();

  /// Carry the journal writer through the existing post entry point. Nested
  /// status/receipt calls and other envelopes never use this callback.
  Future<T> withIngestAttempt<T>(
    Map<String, Object?> body,
    Future<void> Function() before,
    Future<T> Function() send,
  ) => runZoned(
    send,
    zoneValues: {
      _ingestAttempt: (
        client: this,
        digest: v3HashForRequest(body),
        before: before,
      ),
    },
  );

  /// Transport role of an already admitted normal operation, including its
  /// ownership/status preparation. This is not a writer or an auth permit.
  static Future<T> withNormalCloud<T>(Future<T> Function() body) {
    if (CloudAvailability.shared != null) {
      CloudAvailability.requireWriteScope(CloudWriteRequirement.normalV3);
    }
    return runZoned(body, zoneValues: {_normalCloudRole: true});
  }

  static Future<T> withNetworkCheckpoint<T>(
    Future<void> Function() checkpoint,
    Future<T> Function() body,
  ) => runZoned(body, zoneValues: {_networkCheckpoint: checkpoint});

  V3Http({
    required this.origin,
    required this.publicKey,
    required http.Client client,
    required this.token,
    required this.current,
    this.sendGate,
    this.sendBudget,
    this.normalSendBudget,
    this.ownershipGate,
    this.statusReads,
    this.responseTimeout = uploadRequestResponseLimit,
  }) : _client = client;

  /// Reservation/consumption budget (D95 §4). Every real HTTP attempt of this
  /// transport — business requests AND the own-snapshot/status reads — reserves
  /// here and is consumed only when it reaches the raw sink.
  final StatusReadCache? statusReads;
  final SendBudget? sendBudget;
  final SendBudget? normalSendBudget;
  final _stampByRequest = <String, String>{};
  bool _pinsEvicted = false;
  final String origin, publicKey;

  /// Private: only handed to the egress (never exposed, EM-P3-B).
  final http.Client _client;
  final Future<String?> Function({String? rejected}) token;
  final Future<bool> Function() current;

  /// Send-time budget gate (P2-D): 실제 HTTP send 직전에 소비·검사한다.
  /// 첫 시도·401 재시도마다 호출되며, false면 보내지 않고
  /// `budget_exhausted`(retryable)를 던진다. null이면 제한 없다.
  final V3SendGate? sendGate;

  /// Caller wait per header/body phase; the registered actual lifetime has no timeout.
  final Duration responseTimeout;
  OwnershipUploadGate? ownershipGate;
  OwnershipUploadGate? _ownership() =>
      ownershipGate ??= OwnershipUploadGate.forCurrentUnit();
  @override
  OwnershipUploadGate? get ownershipUploadGate => _ownership();
  @override
  Future<OwnershipLocalRules?> localOwnershipRules() async =>
      _ownership()?.localRules();
  @override
  Future<String?> signingControlRevision() async {
    // No ownership gate at all = no ownership enforcement on this transport
    // (tooling/tests): the explicit fresh-account value. With a gate, only an
    // applied complete snapshot supplies a value; otherwise null = hold.
    final gate = _ownership();
    if (gate == null) return '0';
    return (await gate.appliedView())?.accountControlRevision;
  }

  @override
  Future<AppliedPin?> signingPin() async {
    final gate = _ownership();
    if (gate == null) return const AppliedPin('0', '');
    final view = await gate.appliedView();
    return view == null
        ? null
        : AppliedPin(view.accountControlRevision, view.publicationStamp);
  }

  @override
  void notePreparation(String requestId, String stamp) {
    if (stamp.isEmpty) return;
    _stampByRequest.remove(requestId);
    _stampByRequest[requestId] = stamp;
    while (_stampByRequest.length > 512) {
      _stampByRequest.remove(_stampByRequest.keys.first);
      // A pin was discarded: an unpinned packet can no longer be told apart
      // from an evicted one, so unknown pins are rebuilt, never sent (720-P2-C).
      _pinsEvicted = true;
    }
  }

  @override
  Future<void> refreshOwnershipRulesIfDue() async =>
      _ownership()?.refreshSnapshotIfDue(_ownershipSnapshot);

  @override
  Future<void> checkOwnership(
    Map<String, Object?> context, {
    bool refresh = true,
  }) async {
    final gate = _ownership();
    if (gate == null) return;
    // Receipt/manifest-only recovery must not spend a fresh batch status on
    // every slice. Each actual raw batch still evaluates authenticated status;
    // production readers share it for at most 30s and invalidate known changes.
    if (!refresh && (await gate.read())?.blocked != true) return;
    // A cached restriction never becomes an auth/DB-owner verdict.
    if (!await gate.beginStatusProbe()) {
      throw const V3Failure(
        'ownership_blocked',
        retryable: false,
        queueHold: true,
        retryAfter: Duration(seconds: 60),
      );
    }
    await post('community-account/status', {
      'protocol': 1,
      if (context['connection_id'] != null)
        'connection_id': context['connection_id'],
    }, cloudWriteRequirement: CloudWriteRequirement.normalV3);
    try {
      await gate.requireAllowed();
    } on OwnershipUploadHold {
      throw const V3Failure(
        'ownership_blocked',
        retryable: false,
        queueHold: true,
        retryAfter: Duration(seconds: 60),
      );
    }
  }

  /// Complete own snapshot over this client's authenticated transport; any
  /// failure is "unknown" (the caller keeps the block).
  Future<OwnershipSnapshot?> _ownershipSnapshot() =>
      OwnershipSnapshotCollector(({
        required snapshotRevision,
        required afterExclusionId,
        required afterReuploadId,
      }) async {
        try {
          return OwnershipStatusPage.parse(
            await post('community-ingest-v3/ownership-status', {
              'protocol': 3,
              'request_id': newUuidV4(),
              'snapshot_revision': snapshotRevision,
              'after_exclusion_id': afterExclusionId,
              'limit': 100,
              'after_reupload_id': afterReuploadId,
            }),
          );
        } on V3Failure catch (e) {
          if (e.code == 'ownership_snapshot_changed') {
            throw const OwnershipSnapshotChanged();
          }
          rethrow;
        }
      }).collect();

  bool _ownershipWrite(String route, Map body) =>
      route == 'community-ingest-v3' ||
      route.startsWith('community-ingest-v3/manifest') ||
      route.endsWith('/commit') ||
      route.contains('/reconcile') ||
      route.contains('/challenge/') ||
      (route.startsWith('community-ingest-v3/attestation/') &&
          body['purpose'] == 'upload');
  @override
  Future<Map<String, Object?>> nonce(Map<String, Object?> body) =>
      post('community-ingest-v3/attestation/nonce', body);
  @override
  Future<Map<String, Object?>> session(Map<String, Object?> body) =>
      post('community-ingest-v3/attestation/session', body);
  @override
  Future<Map<String, Object?>> post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
    CloudWriteRequirement cloudWriteRequirement = CloudWriteRequirement.legacy,
  }) async {
    // A status read used to admit a normal mutation is also a normal Cloud
    // operation. Direct auth/status callers retain their explicit legacy mode.
    final requirement =
        Zone.current[_normalCloudRole] == true ||
            route == 'community-ingest-v3' ||
            route == 'community-ingest-v3/receipts' ||
            route == v3ReportStateRoute ||
            (route.startsWith('community-ingest-v3/attestation/') &&
                body['purpose'] == 'upload')
        ? CloudWriteRequirement.normalV3
        : cloudWriteRequirement;
    if (CloudAvailability.shared != null) {
      CloudAvailability.requireWriteScope(requirement);
    }
    final cache = statusReads;
    if (cache == null) {
      return _post(
        route,
        body,
        compressed: compressed,
        requirement: requirement,
      );
    }
    if (!await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    if (route == 'community-account/status') {
      final access = await token();
      if (access == null || access.isEmpty) {
        throw const V3Failure('auth_required', retryable: false);
      }
      final cloud = CloudAvailability.shared;
      if (await cloud?.coolingDown() ?? false) {
        throw V3Failure(
          'cloud_cooldown',
          retryable: true,
          httpStatus: cloud!.rateLimited ? 429 : 503,
          retryAfter:
              cloud.nextAttemptAt?.difference(cloud.now()) ??
              const Duration(seconds: 60),
        );
      }
      final Map<String, Object?> value;
      try {
        value = await cache.read(
          origin: origin,
          publicKey: publicKey,
          token: access,
          connection: body['connection_id'] as String?,
          load: () async {
            try {
              return await _post(
                route,
                body,
                compressed: compressed,
                requirement: requirement,
              );
            } on V3Failure catch (e) {
              throw StatusReadError(
                e,
                e.code,
                e.httpStatus,
                e.retryable,
                e.retryAfter,
              );
            }
          },
        );
      } on StatusReadError catch (e) {
        if (e.source is V3Failure) throw e.source;
        throw V3Failure(
          e.code,
          httpStatus: e.status,
          retryable: e.retryable,
          retryAfter: e.wait ?? const Duration(seconds: 60),
          queueHold: e.status == 403,
        );
      }
      if (!await current()) {
        throw const V3Failure('context_mismatch', retryable: false);
      }
      try {
        await _ownership()?.acceptStatus(
          value,
          _ownershipSnapshot,
          refreshWhileAllowed: false,
        );
      } on FormatException {
        throw const V3Failure(
          'ownership_control_unavailable',
          retryable: true,
          queueHold: true,
          retryAfter: Duration(seconds: 60),
        );
      }
      return value;
    }
    final changes = StatusReadCache.changesStatus(route);
    if (changes) cache.invalidate();
    try {
      return await _post(
        route,
        body,
        compressed: compressed,
        requirement: requirement,
      );
    } finally {
      if (changes) cache.invalidate();
    }
  }

  Future<Map<String, Object?>> _post(
    String route,
    Map<String, Object?> body, {
    bool compressed = false,
    required CloudWriteRequirement requirement,
  }) async {
    final cloud =
        requirement == CloudWriteRequirement.normalV3 ||
            route == 'community-account/status'
        ? CloudAvailability.shared
        : null;
    final kind = RoutePolicy.classify(route);
    if (kind == null) throw ArgumentError('route');
    if (route == 'community-ingest-v3') {
      await checkOwnership(body);
    }
    final gate = _ownership();
    final egress = OwnershipEgress(
      sink: _client,
      origin: origin,
      publicKey: publicKey,
      readiness: gate?.sendReadiness,
      fenceKey: gate?.dbNamespace,
      budget:
          sendBudget ??
          (sendGate == null ? null : LegacySendGateBudget(sendGate!)) ??
          (Zone.current[_normalCloudRole] == true &&
                  (route == 'community-ingest-v3' ||
                      route.startsWith('community-ingest-v3/'))
              ? normalSendBudget
              : null),
    );
    String? rejected;
    final checkpoint =
        Zone.current[_networkCheckpoint] as Future<void> Function()?;
    for (var attempt = 0; attempt < 2; attempt++) {
      await checkpoint?.call();
      final probe = http.Request(
        'POST',
        Uri.parse(
          '${origin.replaceFirst(RegExp(r'/+$'), '')}/functions/v1/$route',
        ),
      );
      final pass = await cloud?.admit(probe, requirement: requirement);
      if (pass?.refusal != null) {
        throw V3Failure(
          'cloud_cooldown',
          retryable: true,
          httpStatus: cloud!.rateLimited ? 429 : 503,
          retryAfter: Duration(
            seconds:
                int.tryParse(pass!.refusal!.headers['retry-after'] ?? '') ?? 45,
          ),
        );
      }
      var rawOwnsPass = false;
      try {
        final abort = Completer<void>();
        final packet = FrozenPacket(
          kind: kind,
          route: route,
          body: body,
          compressed: compressed,
          abortTrigger: abort.future,
          preparationStamp: body['request_id'] is String
              ? (_stampByRequest[body['request_id']] ??
                    (_pinsEvicted ? 'unknown-pin' : null))
              : null,
        );
        // 1) every asynchronous preparation (current/token/401 token/budget
        //    reservation), 2) the ownership write check, 3) ONE fenced,
        //    synchronous commit: view check + bytes + budget consume + raw sink.
        final prepared = await egress.prepareAttempt(
          packet,
          current: checkpoint == null
              ? current
              : () async {
                  if (!await current()) return false;
                  await checkpoint();
                  return true;
                },
          token: token,
          rejected: rejected,
        );
        final access = prepared.access;
        if (_ownershipWrite(route, body)) {
          try {
            await _ownership()?.requireAllowed();
          } on OwnershipUploadHold {
            prepared.reservation.cancel();
            throw const V3Failure(
              'ownership_blocked',
              retryable: false,
              queueHold: true,
              retryAfter: Duration(seconds: 60),
            );
          }
        }
        final journal = Zone.current[_ingestAttempt];
        if (route == 'community-ingest-v3' &&
            journal
                is ({
                  V3Http client,
                  String digest,
                  Future<void> Function() before,
                }) &&
            identical(journal.client, this) &&
            journal.digest == v3HashForRequest(body)) {
          try {
            await journal.before();
          } catch (_) {
            prepared.reservation.cancel();
            rethrow;
          }
        }
        final headersReady = Completer<void>();
        void abortRequest() {
          if (!abort.isCompleted) abort.complete();
        }

        // Enroll BEFORE submit can enter its one raw sink. Header completion is
        // not request completion: the same source Future owns the bounded body.
        Future<({
          http.StreamedResponse response,
          List<int> bytes,
          Duration? cloudWait,
        })>
        rawStart() async {
          rawOwnsPass = true;
          var cloudHandled = false;
          try {
            final response = await (await egress.submit(
              packet,
              prepared,
            )).actualResponse;
            headersReady.complete();
            final bytes = <int>[];
            await for (final chunk in response.stream) {
              if (bytes.length + chunk.length > 1024 * 1024) {
                throw const FormatException('response_too_large');
              }
              bytes.addAll(chunk);
            }
            Duration? cloudWait;
            if (cloud != null && pass != null) {
              cloudHandled = true;
              cloudWait = await cloud.observeCompleted(
                pass,
                probe,
                response,
                bytes,
              );
            }
            return (response: response, bytes: bytes, cloudWait: cloudWait);
          } catch (error, stack) {
            if (!cloudHandled && cloud != null && pass != null) {
              await cloud.abandon(pass);
            }
            if (!headersReady.isCompleted) {
              headersReady.completeError(error, stack);
            }
            rethrow;
          }
        }

        final headerWait = headersReady.future.timeout(
          responseTimeout,
          onTimeout: () {
            abortRequest();
            throw TimeoutException('response_headers_timeout', responseTimeout);
          },
        );
        final execution = AuthExecutionContext.current;
        final actual =
            Future<({
              http.StreamedResponse response,
              List<int> bytes,
              Duration? cloudWait,
            })>.sync(
              () => execution == null
                  ? rawStart()
                  : execution.runActual(rawStart),
            );
        // Observe the ORIGINAL result even if headers/caller timed out before it
        // could be awaited. This does not replace its value/error or settle it.
        actual.then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            if (!headersReady.isCompleted) {
              headersReady.completeError(error, stack);
            }
          },
        );
        late final ({
          http.StreamedResponse response,
          List<int> bytes,
          Duration? cloudWait,
        })
        completed;
        try {
          await headerWait;
          completed = await actual.timeout(
            responseTimeout,
            onTimeout: () {
              abortRequest();
              throw TimeoutException('response_body_timeout', responseTimeout);
            },
          );
        } catch (error) {
          abortRequest();
          prepared.reservation.cancel();
          if (attempt != 0 && error is V3PreSubmitFailure) {
            throw V3Failure(
              error.code,
              retryable: error.retryable,
              reason: error.reason,
              queueHold: error.queueHold,
              retryAfter: error.retryAfter,
            );
          }
          rethrow;
        }
        final response = completed.response;
        final responseBytes = completed.bytes;
        final canRefreshBearer =
            response.statusCode == 401 &&
            attempt == 0 &&
            route != v3ReportStateRoute;
        if (route == v3ReportStateRoute && response.statusCode == 401) {
          statusReads?.invalidate();
          throw V3Failure(
            'report_state_denied',
            retryable: false,
            httpStatus: response.statusCode,
          );
        }
        if (route == v3ReportStateRoute &&
            (response.statusCode == 429 || response.statusCode >= 500)) {
          final seconds = int.tryParse(response.headers['retry-after'] ?? '');
          throw V3Failure(
            'report_state_unavailable',
            retryable: true,
            httpStatus: response.statusCode,
            retryAfter: Duration(seconds: (seconds ?? 30).clamp(1, 86400)),
          );
        }
        if (response.statusCode == 401 || response.statusCode == 403) {
          statusReads?.invalidate();
        }
        Object? value;
        try {
          value = jsonDecode(utf8.decode(responseBytes));
        } on FormatException {
          if (canRefreshBearer) {
            rejected = access;
            continue;
          }
          if (response.statusCode == 403) {
            throw const V3Failure(
              'http_403',
              retryable: true,
              queueHold: true,
              httpStatus: 403,
              retryAfter: Duration(seconds: 60),
            );
          }
          throw const FormatException('response_invalid');
        }
        if (canRefreshBearer) {
          final error = value is Map && value['error'] is Map
              ? value['error'] as Map
              : const {};
          final code = error['code'];
          final rejectedUploadSession =
              route == 'community-ingest-v3' &&
              body['session_id'] is String &&
              code is String &&
              uploadSessionRejected(
                code,
                status: response.statusCode,
                mode: attestationRetryMode(error['retry_mode']),
              );
          if (!rejectedUploadSession) {
            rejected = access;
            continue;
          }
        }
        if (value is! Map) {
          if (response.statusCode == 403) {
            throw const V3Failure(
              'http_403',
              retryable: true,
              queueHold: true,
              httpStatus: 403,
              retryAfter: Duration(seconds: 60),
            );
          }
          throw const FormatException('response_invalid');
        }
        if (!await current()) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        final controlSource = route == 'community-account/status'
            ? OwnershipControlSource.status
            : (route.endsWith('/receipts') || route == v3ReportStateRoute)
            ? OwnershipControlSource.receipts
            : OwnershipControlSource.denial;
        if ((route == 'community-account/status' ||
                route.endsWith('/receipts') ||
                route == v3ReportStateRoute ||
                response.statusCode == 403) &&
            value.containsKey('account_upload')) {
          try {
            if (route == 'community-account/status') {
              // Per-batch status keeps its fixed request sequence: it only fetches the
              // snapshot to RELEASE a block. Refreshing an allowed account's lists
              // is done by the uploader/background/gate entrances (and the card).
              if (statusReads == null) {
                await _ownership()?.acceptStatus(
                  value,
                  _ownershipSnapshot,
                  refreshWhileAllowed: false,
                );
              }
            } else {
              await _ownership()?.accept(value, controlSource);
            }
          } on FormatException {
            if (response.statusCode != 403) {
              throw const V3Failure(
                'ownership_control_unavailable',
                retryable: true,
                queueHold: true,
                retryAfter: Duration(seconds: 60),
              );
            }
            // An unrecognised 403 still keeps its original pending evidence.
          }
        }
        statusReads?.observeControl(value);
        if (response.statusCode < 200 || response.statusCode >= 300) {
          final e = value['error'] is Map ? value['error'] as Map : const {};
          final code = e['code'];
          final seconds =
              int.tryParse(response.headers['retry-after'] ?? '') ??
              (e['retry_after_seconds'] is int
                  ? e['retry_after_seconds'] as int
                  : 30);
          final publicCode =
              code is String && RegExp(r'^[a-z0-9_]{1,80}$').hasMatch(code)
              ? code
              : 'request_failed';
          Map<String, Object?>? writeRefusal;
          BigInt? refreshRevision;
          if (route == 'community-ingest-v3' &&
              body['purpose'] == 'upload' &&
              response.statusCode == 403 &&
              e['retry_mode'] == null) {
            try {
              final control = AccountUploadControl.parse(
                value['account_upload'],
              );
              final refusal = value['write_refusal'];
              if (publicCode == 'ownership_blocked' &&
                  e['retryable'] == false &&
                  control.blocked &&
                  v3RefusalRevision(refusal, body) == control.revision &&
                  (!value.containsKey('ownership_block_version') ||
                      value['ownership_block_version'] is int &&
                          value['ownership_block_version'] == 1) &&
                  gate?.owner == body['account_id'] &&
                  await gate?.isCurrent() == true) {
                final applied = await gate!.read();
                if (applied?.blocked == true &&
                    applied!.revision >= control.revision) {
                  writeRefusal = (refusal as Map).cast<String, Object?>();
                }
              }
              final original = BigInt.tryParse(
                '${body['account_control_revision']}',
              );
              if (publicCode == 'ownership_refresh_required' &&
                  e['request_id'] == body['request_id'] &&
                  !control.blocked &&
                  original != null &&
                  original < control.revision) {
                refreshRevision = control.revision;
              }
            } on FormatException {
              /* malformed/unknown denial never proves no storage */
            }
          }
          if (response.statusCode == 403 &&
              publicCode == 'ownership_refresh_required') {
            await _ownership()?.markRefreshNeeded();
          }
          final mode = attestationRetryMode(e['retry_mode']);
          final rejectedSession = body['session_id'];
          if (rejectedSession is String &&
              uploadSessionRejected(
                publicCode,
                status: response.statusCode,
                mode: mode,
              )) {
            // A marker is matched to the cached session under the issuance lease.
            // A late denial for S0 cannot clear the newly issued S1.
            await SecureAttestationPending.rejectUploadSession(rejectedSession);
          }
          final serverWait = Duration(
            seconds: response.statusCode == 403
                ? seconds.clamp(60, 86400)
                : seconds.clamp(1, 86400),
          );
          // A real shared cooldown (240~360s) must not be hidden by the 30s
          // server hint: retryAfter drives both the handshake retry and the
          // caller's wait, so all V3 paths reflect the actual cooldown end.
          final cloudWait = completed.cloudWait;
          final effectiveRetryAfter =
              cloudWait != null && cloudWait > serverWait
              ? cloudWait
              : serverWait;
          throw V3ServerFailure._(
            publicCode,
            route: route,
            requestId: body['request_id'] as String?,
            requestDigest: route == 'community-ingest-v3'
                ? v3HashForRequest(body)
                : null,
            serverTrace: e['request_id'] is String
                ? e['request_id'] as String
                : null,
            definitiveOwnershipRejection: writeRefusal != null,
            writeRefusal: writeRefusal,
            firstSubmission: attempt == 0,
            definitiveSchemaRejection:
                route == 'community-ingest-v3' &&
                body['purpose'] == 'upload' &&
                response.statusCode == 422 &&
                publicCode == 'schema_invalid' &&
                e['retryable'] == false &&
                e['retry_mode'] == null,
            refreshRevision: refreshRevision,
            httpStatus: response.statusCode,
            queueHold:
                response.statusCode == 403 &&
                !const {
                  'signature_invalid',
                  'upload_session_required',
                  'upload_session_expired',
                  'session_expired',
                  'session_invalid',
                  'attestation_required',
                  'reattest_required',
                }.contains(publicCode),
            retryable:
                e['retryable'] == true ||
                response.statusCode == 429 ||
                response.statusCode >= 500,
            mode: attestationRetryMode(e['retry_mode']),
            reason: publicAttestationReason(e['reason_code']),
            retryAfter: effectiveRetryAfter,
          );
        }
        return value.cast<String, Object?>();
      } finally {
        if (!rawOwnsPass && cloud != null && pass != null) {
          await cloud.abandon(pass);
        }
      }
    }
    throw const V3Failure('needs_auth', retryable: false);
  }
}
