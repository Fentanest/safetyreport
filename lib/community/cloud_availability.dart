import 'dart:async';
import 'dart:convert';
import 'dart:io' show HttpDate;
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:flutter/foundation.dart';

import 'package:sqflite/sqflite.dart' show Transaction;

import 'community_store.dart';
import 'lease_liveness.dart';
import 'diagnostics/runtime_diagnostics.dart';

typedef CloudWriteExecutor =
    Future<T> Function<T>(Future<T> Function(Transaction tx) body);

/// Normal V3 must join its fixed authority; other callers retain their writer.
enum CloudWriteRequirement { legacy, normalV3 }

class CloudWriteScopeMissing implements Exception {
  const CloudWriteScopeMissing();
  @override
  String toString() => 'normal_cloud_write_scope_required';
}

/// 연속 실패 점증의 기준값(초) — 첫 실패 300초, 2배씩, 상한 1800초(30분).
/// PC `community_upload_policy.py`·공용 원칙(cloud-retry-brief)과 같은 식: 300·2^(n-1).
const int cloudBaseRetrySeconds = 300;
const int cloudMaxRetrySeconds = 1800;

/// 점증 기준값에 적용하는 균등 지터 비율(±20%).
const double cloudJitterFraction = 0.2;

/// 연속 실패 n(1부터)에 대한 점증 쿨다운 기준값(지터 적용 전, 상한 1800초).
double escalatedCooldownBaseSeconds(int consecutiveFailures) {
  var seconds = cloudBaseRetrySeconds.toDouble();
  var remaining = consecutiveFailures - 1;
  while (remaining > 0 && seconds < cloudMaxRetrySeconds) {
    seconds *= 2;
    remaining--;
  }
  return min(seconds, cloudMaxRetrySeconds.toDouble());
}

/// One durable service cooldown shared by foreground and Workmanager isolates.
/// Only community HTTP clients use this transport; SafetyReport collection and
/// healthy OAuth requests keep their existing cadence.
class CloudAvailability extends ChangeNotifier {
  CloudAvailability(
    this.store,
    this.url, {
    DateTime Function()? now,
    Random? random,
    LeaseLiveness? liveness,
  }) : now = now ?? DateTime.now,
       random = random ?? Random(),
       liveness = liveness ?? LeaseLiveness.system;

  // Operation-local, inherited by its actual HTTP completion. Never a global
  // fallback writer: normalV3 admission rejects missing assembly before raw I/O.
  static final _writeZone = Object();
  static CloudWriteExecutor? get operationWriteExecutor =>
      Zone.current[_writeZone] as CloudWriteExecutor?;
  static Future<T> withWriteExecutor<T>(
    CloudWriteExecutor writer,
    Future<T> Function() body,
  ) => runZoned(body, zoneValues: {_writeZone: writer});

  /// Independent account refresh uses its own status/probe path.
  static Future<T> withoutWriteExecutor<T>(Future<T> Function() body) =>
      runZoned(body, zoneValues: {_writeZone: null});

  /// Check before cached status/deadline reads too: those can repair Cloud SQL.
  static void requireWriteScope(CloudWriteRequirement requirement) {
    if (requirement == CloudWriteRequirement.normalV3 &&
        operationWriteExecutor == null) {
      throw const CloudWriteScopeMissing();
    }
  }

  Future<T> _write<T>(Future<T> Function(Transaction tx) body) {
    final writer = operationWriteExecutor;
    return writer == null ? store.transaction(body) : writer<T>(body);
  }

  /// 확인 잠금 소유자 이름을 만들고, 남은 잠금의 소유자가 죽었는지 판정한다([LeaseLiveness]).
  final LeaseLiveness liveness;
  static CloudAvailability? shared;
  static final _readControlZone = Object();

  /// The pre-bootstrap confirmation reads the existing shared file. Its
  /// cooldown and probe bookkeeping must not replace an installed gate.
  static CloudAvailability? get forEgress =>
      Zone.current[_readControlZone] as CloudAvailability? ?? shared;

  static Future<T> withExistingReadControl<T>(
    CloudAvailability availability,
    Future<T> Function() body,
  ) => runZoned(body, zoneValues: {_readControlZone: availability});
  final CommunityStore store;
  final String url;
  final DateTime Function() now;

  /// 지터 난수원. 실제 실행은 기기마다 다른 지터를 내도록 기본 `Random()`을 쓰고,
  /// 시험은 고정값을 주입해 쿨다운 시각을 결정적으로 만든다.
  final Random random;
  String get key => 'cloud_availability:${projectNamespace(url)}';

  /// 연속 실패 횟수 영속 키(마감과 함께 쓰고 지운다 — 성공하면 둘 다 지워 n=0).
  String get _failuresKey => '$key:failures';
  DateTime? nextAttemptAt;
  bool rateLimited = false;
  String get _policyKey => '$key:server_wait_v1';

  Future<DateTime?> deadline() async {
    var raw = await store.meta(key);
    // Old holds did not distinguish a server instruction from an ordinary
    // network failure. They cannot remain an authority to suppress new checks.
    final policy = await store.meta(_policyKey);
    rateLimited = policy == '429';
    if (!const {'429', '503'}.contains(policy) &&
        (raw != null || await store.meta(_failuresKey) != null)) {
      await _write((tx) async {
        if (await store.meta(key, tx) == raw &&
            await store.meta(_policyKey, tx) == policy) {
          await tx.delete(
            'meta',
            where: 'key IN (?,?,?)',
            whereArgs: [key, _failuresKey, _policyKey],
          );
        }
      });
      raw = await store.meta(key);
      RuntimeDiagnostics.backgroundCheck(
        'legacy_wait_cleared',
        actualHttp: false,
      );
    }
    nextAttemptAt = raw == null ? null : DateTime.tryParse(raw);
    return nextAttemptAt;
  }

  Future<bool> coolingDown() async {
    final at = await deadline();
    return at != null && now().isBefore(at);
  }

  /// 현재까지 기록된 연속 실패 횟수(진단·시험용). 성공하면 0으로 돌아간다.
  Future<int> consecutiveFailures() async =>
      int.tryParse(await store.meta(_failuresKey) ?? '0') ?? 0;

  double _withJitter(double seconds) {
    final factor = 1 + (random.nextDouble() * 2 - 1) * cloudJitterFraction;
    return seconds * factor;
  }

  Future<void> failed({double? retryAfterSeconds, int? statusCode}) async {
    if (statusCode != 429 && statusCode != 503) return;
    await deadline();
    await _write((tx) async {
      final failures =
          (int.tryParse(await store.meta(_failuresKey, tx) ?? '0') ?? 0) + 1;
      final escalated = _withJitter(escalatedCooldownBaseSeconds(failures));
      final until = now().add(
        Duration(
          milliseconds: (max(escalated, retryAfterSeconds ?? 0) * 1000).ceil(),
        ),
      );
      final old = DateTime.tryParse(await store.meta(key, tx) ?? '');
      final at = old != null && old.isAfter(until) ? old : until;
      await store.setMeta(key, isoUtc(at), tx);
      await store.setMeta(_failuresKey, '$failures', tx);
      await store.setMeta(_policyKey, '$statusCode', tx);
      RuntimeDiagnostics.backgroundCheck(
        'server_wait',
        actualHttp: true,
        httpStatus: statusCode,
        failures: failures,
        retryAfterSeconds: max(0, at.difference(now()).inSeconds),
      );
      nextAttemptAt = at;
      rateLimited = statusCode == 429;
    });
    notifyListeners();
  }

  /// A successful live status clears only the wait observed before that read.
  /// A concurrent newer server instruction remains authoritative.
  Future<void> recovered(DateTime? observed) async {
    if (observed == null) return;
    await _write((tx) async {
      if (await store.meta(key, tx) != isoUtc(observed)) return;
      await tx.delete(
        'meta',
        where: 'key IN (?,?,?)',
        whereArgs: [key, _failuresKey, _policyKey],
      );
      nextAttemptAt = null;
      rateLimited = false;
    });
    notifyListeners();
  }

  Future<void> ensureCooldown() async {
    // An upper caller's generic failure is not a server wait instruction.
    // Keep for source compatibility; callers must record an actual 429/503.
  }

  Future<http.StreamedResponse> send(
    http.BaseRequest request,
    http.Client client,
  ) async {
    final pass = await admit(request);
    if (pass.refusal != null) return pass.refusal!;
    return complete(pass, request, () => client.send(request));
  }

  /// D95 §3.2: the asynchronous PRE-send part (cooldown + probe lease). The
  /// egress calls this in `prepareAttempt`; nothing here runs after the final
  /// raw submission.
  Future<CloudPass> admit(
    http.BaseRequest request, {
    CloudWriteRequirement requirement = CloudWriteRequirement.legacy,
  }) async {
    requireWriteScope(requirement);
    if (request.url.origin != Uri.parse(url).origin) {
      return CloudPass._(
        null,
        null,
        false,
        '',
        external: true,
        requirement: requirement,
      );
    }
    final at = await deadline();
    final probe =
        at != null || request.url.path.endsWith('/community-account/status');
    final owner = liveness.mint();
    // 업데이트·강제 종료로 죽은 프로세스가 status 요청 중에 잡은 잠금은 만료(45초)까지 남는다. 소유자가 확실히 죽었으면
    // 그 줄만 치운다(소유자가 같을 때만 지우는 releaseLease). 살아 있거나 모르면 건드리지 않는다.
    if (probe) await _clearDeadProbeOwner();
    final waiting = at != null && now().isBefore(at);
    if (waiting ||
        (probe &&
            !await _write(
              (tx) => store.acquireLease(
                '$key:probe',
                owner,
                const Duration(seconds: 45),
                executor: tx,
              ),
            ))) {
      if (request.url.path.endsWith('/community-account/status')) {
        RuntimeDiagnostics.backgroundCheck(
          waiting ? 'status_cooldown' : 'status_probe_busy',
          actualHttp: false,
        );
      }
      return CloudPass._(
        http.StreamedResponse(
          Stream.value(
            utf8.encode('{"error":{"code":"cloud_cooldown","retryable":true}}'),
          ),
          503,
          headers: {
            'retry-after': '${max(1, (at?.difference(now()).inSeconds ?? 45))}',
          },
          request: request,
        ),
        at,
        probe,
        owner,
        requirement: requirement,
      );
    }
    return CloudPass._(null, at, probe, owner, requirement: requirement);
  }

  Future<void> _clearDeadProbeOwner() async {
    try {
      final name = '$key:probe';
      final row = await store.leaseRow(name);
      final owner = row?['owner'];
      final until = row?['until'];
      if (owner is! String ||
          until is! String ||
          until.compareTo(isoUtc(DateTime.now())) <= 0) {
        return;
      }
      if (liveness.judge(owner) == LeaseOwnerLiveness.dead) {
        await _write((tx) => store.releaseLease(name, owner, tx));
      }
    } catch (_) {
      // 판정·정리에 실패하면 지금처럼 만료까지 기다린다(잠금을 약하게 만들지 않는다).
    }
  }

  /// The request was refused BEFORE submission (ownership hold, budget,
  /// identity...): hands the probe lease back. Nothing was sent, so this is
  /// NOT a network failure and no cooldown/failure count is recorded.
  Future<void> abandon(CloudPass pass) async {
    requireWriteScope(pass.requirement);
    if (pass.external || pass.refusal != null || !pass.probe) return;
    await _write((tx) => store.releaseLease('$key:probe', pass.owner, tx));
  }

  /// A still-running verification (`same_request`, one-minute lease) must be
  /// re-read inside that minute rather than behind the five-minute shared
  /// cooldown. Any other 503 keeps the shared cooldown: the server sends an
  /// expired nonce as 409, so a 503 carrying that code is an unexpected shape
  /// and must stay visible instead of silently skipping the shared wait.
  bool _skipsSharedCooldown(int statusCode, Map? error) {
    if (statusCode != 503 || error == null) return false;
    return error['code'] == 'attestation_unavailable' &&
        error['retry_mode'] == 'same_request';
  }

  /// Observe an ALREADY completed original response. No request start,
  /// timeout or body stream wrapper: V3 keeps its actual Future in runActual.
  /// Returns the remaining shared cooldown that this response actually
  /// recorded/extended, or null when no shared cooldown was written.
  Future<Duration?> observeCompleted(
    CloudPass pass,
    http.BaseRequest request,
    http.StreamedResponse response,
    List<int> body,
  ) async {
    requireWriteScope(pass.requirement);
    if (pass.external) return null;
    try {
      return await _observeCompleted(pass, response, body);
    } finally {
      await abandon(pass);
    }
  }

  Future<Duration?> _observeCompleted(
    CloudPass pass,
    http.StreamedResponse response,
    List<int> body,
  ) async {
    final at = pass.at, probe = pass.probe;
    if (response.statusCode == 429 || response.statusCode == 503) {
      var serverNow = now();
      try {
        serverNow = HttpDate.parse(response.headers['date'] ?? '');
      } catch (_) {}
      double? hint = retryAfter(response.headers['retry-after'], serverNow);
      Map? error;
      try {
        final decoded = jsonDecode(utf8.decode(body));
        error = decoded is Map && decoded['error'] is Map
            ? decoded['error'] as Map
            : null;
        if (error != null) {
          for (final field in ['retryAfterSeconds', 'retry_after_seconds']) {
            final seconds = error[field];
            if (seconds is num && seconds.isFinite && seconds >= 0) {
              hint = max(hint ?? 0, seconds.toDouble());
            }
          }
        }
      } catch (_) {}
      if (_skipsSharedCooldown(response.statusCode, error)) {
        RuntimeDiagnostics.backgroundCheck(
          'http_error',
          actualHttp: true,
          httpStatus: response.statusCode,
        );
        return null;
      }
      await failed(retryAfterSeconds: hint, statusCode: response.statusCode);
      final until = nextAttemptAt;
      return until == null
          ? null
          : (until.isAfter(now())
                ? until.difference(now())
                : Duration.zero);
    } else if (probe && at != null && response.statusCode < 400) {
      // Do not clear a longer deadline recorded by another request.
      await _write((tx) async {
        final current = await store.meta(key, tx);
        if (current == isoUtc(at)) {
          await tx.delete('meta', where: 'key=?', whereArgs: [key]);
          // 성공하면 연속 실패 횟수도 0으로(같은 마감을 지울 때만 — 그 사이 다른 실패가
          // 새 마감을 썼으면 그 실패 횟수를 지우지 않는다).
          await tx.delete('meta', where: 'key=?', whereArgs: [_failuresKey]);
          await tx.delete('meta', where: 'key=?', whereArgs: [_policyKey]);
          nextAttemptAt = null;
          rateLimited = false;
        }
      });
    }
    if (response.statusCode >= 400 &&
        response.statusCode != 429 &&
        response.statusCode != 503) {
      RuntimeDiagnostics.backgroundCheck(
        'http_error',
        actualHttp: true,
        httpStatus: response.statusCode,
      );
    }
    return null;
  }

  /// The POST-send part: observes the response of an already submitted
  /// request ([sending] starts it, or is the egress' original response).
  Future<http.StreamedResponse> complete(
    CloudPass pass,
    http.BaseRequest request,
    Future<http.StreamedResponse> Function() sending,
  ) async {
    requireWriteScope(pass.requirement);
    if (pass.external) return sending();
    try {
      final http.StreamedResponse response;
      final List<int> body;
      try {
        response = await sending().timeout(const Duration(seconds: 32));
        // Read within the timeout too: headers arriving does not mean the body is healthy.
        body = await response.stream.toBytes().timeout(
          const Duration(seconds: 32),
        );
      } catch (error) {
        RuntimeDiagnostics.backgroundCheck(
          error is TimeoutException ? 'timeout' : 'net',
          actualHttp: true,
        );
        rethrow;
      }
      try {
        await _observeCompleted(pass, response, body);
      } catch (error) {
        // The exchange already completed. Failing to record the result in the
        // local community.db is a storage error, not a network one: do not
        // start or extend a shared network cooldown for it.
        RuntimeDiagnostics.localDb('cloud_availability_observe', error);
        rethrow;
      }
      return http.StreamedResponse(
        Stream.value(body),
        response.statusCode,
        headers: response.headers,
        request: request,
        reasonPhrase: response.reasonPhrase,
        isRedirect: response.isRedirect,
        persistentConnection: response.persistentConnection,
      );
    } finally {
      await abandon(pass);
    }
  }
}

double? retryAfter(String? value, DateTime now) {
  if (value == null) return null;
  final seconds = double.tryParse(value.trim());
  if (seconds != null && seconds.isFinite) return max(0, seconds);
  try {
    return max(
      0,
      HttpDate.parse(value).difference(now.toUtc()).inMilliseconds / 1000,
    );
  } catch (_) {
    return null;
  }
}

/// Result of [CloudAvailability.admit]: either a synthetic refusal (cooldown /
/// probe lease taken) that must NOT be counted as a wire submission, or the
/// ticket to [CloudAvailability.complete] after the raw submission.
class CloudPass {
  CloudPass._(
    this.refusal,
    this.at,
    this.probe,
    this.owner, {
    this.external = false,
    this.requirement = CloudWriteRequirement.legacy,
  });
  final http.StreamedResponse? refusal;
  final DateTime? at;
  final bool probe, external;
  final CloudWriteRequirement requirement;
  final String owner;
}

/// TEST-ONLY wrapper (D100): production code reaches the network through
/// `OwnershipEgress` (see `egress_http.dart`); nothing in `lib/` constructs it.
@visibleForTesting
class CloudHttpClient extends http.BaseClient {
  CloudHttpClient(this.inner);
  final http.Client inner;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      CloudAvailability.shared?.send(request, inner) ?? inner.send(request);
  @override
  void close() => inner.close();
}
