/// D95 §3~§5: the ONE ownership egress.
///
/// Every community request that can reach the network is handed to the raw
/// sink HERE and nowhere else. The shape is fixed by the design ruling:
///
/// * [OwnershipEgress.prepareAttempt] — everything asynchronous (current/token,
///   401 refresh, budget reservation) happens before.
/// * [OwnershipEgress.submit] — takes the publication fence, reads the CURRENT
///   applied view (a short, finished metadata read) and calls
///   [OwnershipEgress.commitNow] **synchronously**: validate view + packet,
///   build the real HTTP bytes, consume the budget reservation, hand the
///   request to the private raw sink exactly once. No `await` follows the
///   validation, no user callback exists, and the response I/O is awaited
///   OUTSIDE the fence ([Submission.response]).
/// * [CommitPermit] is created only by [commitNow]; the raw sink refuses a
///   request without one (a structural test enforces that nothing else calls
///   the underlying client).
///
/// The fence serialises snapshot PUBLICATION and the final submit inside one
/// isolate. A second Flutter engine of the same process has its own isolate and
/// therefore its own fence instance; that cross-engine guarantee needs a native
/// process-wide primitive and is reported as an open decision, not claimed.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform, gzip;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException, PlatformException;
import '../community_store.dart' show newUuidV4;
import 'package:http/http.dart' as http;

import '../v3/canonical.dart';
import '../v3/client.dart'
    show V3Failure, V3PreSubmitFailure, V3PreSubmitRebuild;
import 'applied_view.dart';

/// Process-wide backend of the publication fence (D100-1): the native
/// `community_ownership_publication` resource (JVM singleton + file lock in the
/// attestation plugin), so the foreground engine, Worker engines and other
/// processes exclude each other — not only callers inside one isolate.
abstract interface class PublicationBackend {
  /// Non-blocking; true = [id] now holds the lock.
  Future<bool> tryAcquire(String id);
  Future<void> release(String id);
}

class NativePublicationBackend implements PublicationBackend {
  const NativePublicationBackend();
  static const channel = MethodChannel(
    'com.fentanest.mysafetyreport/attestation',
  );
  @override
  Future<bool> tryAcquire(String id) async =>
      await channel.invokeMethod<bool>('ownershipPublicationAcquire', {
        'lease_id': id,
      }) ??
      false;
  @override
  Future<void> release(String id) => channel.invokeMethod<void>(
    'ownershipPublicationRelease',
    {'lease_id': id},
  );
}

/// FIFO, non-reentrant async mutex for ONE physical database inside this
/// isolate, plus the process-wide [backend] lock around every window.
class PublicationFence {
  PublicationFence._();
  static final _byDb = <String, PublicationFence>{};
  factory PublicationFence.forDb(String dbKey) =>
      _byDb.putIfAbsent(dbKey, PublicationFence._);

  /// Production uses the native lock; plain host tests (FLUTTER_TEST) default
  /// to isolate-only and enable a backend explicitly. When a backend exists
  /// and cannot be reached, the window FAILS CLOSED (no fresh send / no
  /// publication) — it is never skipped.
  static PublicationBackend? backend =
      (!kIsWeb &&
          defaultTargetPlatform == TargetPlatform.android &&
          !Platform.environment.containsKey('FLUTTER_TEST'))
      ? const NativePublicationBackend()
      : null;
  static Duration waitLimit = const Duration(seconds: 30);

  Future<void> _tail = Future<void>.value();

  /// Runs [body] alone. [body] must NOT wait on another fence user (no
  /// token/sign/network/other transitions inside) — callers prepare first.
  /// Lock order: (session latch / admission) -> publication fence -> short
  /// metadata transaction. Never acquire the fence inside a SQL transaction.
  Future<T> exclusive<T>(Future<T> Function() body) {
    final done = Completer<void>();
    final previous = _tail;
    _tail = done.future;
    return previous.then((_) async {
      try {
        return await _withBackend(body);
      } finally {
        done.complete();
      }
    });
  }

  Future<T> _withBackend<T>(Future<T> Function() body) async {
    final b = backend;
    if (b == null) return body();
    final id = newUuidV4();
    final waiting = Stopwatch()..start();
    while (true) {
      bool got;
      try {
        got = await b.tryAcquire(id);
      } on MissingPluginException {
        throw const V3Failure('ownership_fence_unavailable', retryable: true);
      } on PlatformException {
        throw const V3Failure('ownership_fence_unavailable', retryable: true);
      }
      if (got) break;
      if (waiting.elapsed >= waitLimit) {
        throw const V3Failure('ownership_fence_busy', retryable: true);
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    try {
      return await body();
    } finally {
      try {
        await b.release(id);
      } catch (_) {
        // The lease ends with its owner; an unreachable release is retried by
        // engine detach / process death on the native side.
      }
    }
  }
}

/// A reservation of ONE attempt of the slice budget. Reserving may wait;
/// [consume] (synchronous) happens only when the request reaches the raw sink.
class BudgetReservation {
  BudgetReservation._(this._onConsume, this._onCancel, this.control);

  /// Always-valid reservation for transports without a budget.
  BudgetReservation.unlimited()
    : _onConsume = (() => true),
      _onCancel = (() {}),
      control = false;

  final bool Function() _onConsume;
  final void Function() _onCancel;
  final bool control;
  bool _open = true;
  bool get isOpen => _open;

  /// Synchronous. false = the budget/deadline no longer allows the attempt;
  /// nothing is consumed in that case.
  bool consume() {
    if (!_open) return false;
    _open = false;
    return _onConsume();
  }

  /// Not submitted: hands the reservation back, committed attempts unchanged.
  void cancel() {
    if (!_open) return;
    _open = false;
    _onCancel();
  }
}

abstract interface class SendBudget {
  /// null = exhausted (budget or deadline).
  Future<BudgetReservation?> reserve({bool control = false});
}

const communityUploadRequestInterval = Duration(milliseconds: 1100);

/// Space actual attempts, including retries, before the publication fence.
/// A canceled reservation does not advance the clock. A competing reservation
/// must still pass the interval at synchronous commit.
class SpacedSendBudget implements SendBudget {
  SpacedSendBudget(
    this.interval, {
    Duration Function()? elapsed,
    Future<void> Function(Duration)? sleep,
  }) : _elapsed = elapsed ?? (() => _clock.elapsed),
       _sleep = sleep ?? Future<void>.delayed;

  static final _clock = Stopwatch()..start();
  final Duration interval;
  final Duration Function() _elapsed;
  final Future<void> Function(Duration) _sleep;
  Duration? _last;

  Duration _remaining(Duration now) {
    final last = _last;
    return last == null ? Duration.zero : interval - (now - last);
  }

  @override
  Future<BudgetReservation?> reserve({bool control = false}) async {
    final wait = _remaining(_elapsed());
    if (wait > Duration.zero) {
      // Dart timers have millisecond resolution.
      await _sleep(Duration(milliseconds: (wait.inMicroseconds + 999) ~/ 1000));
    }
    return BudgetReservation._(
      () {
        final now = _elapsed();
        if (_remaining(now) > Duration.zero) return false;
        _last = now;
        return true;
      },
      () {},
      control,
    );
  }
}

/// Slice budget: `committed` counts business attempts that reached the raw
/// sink; outstanding reservations are subtracted from what is available.
///
/// OPEN DECISION (reported to the orchestrator): D95 §4 asks that own-snapshot
/// (ownership-status) reads count against the slice's TOTAL limit. Existing
/// slice tests pin the BUSINESS composition of `maxRequests` (e.g. ACK +
/// receipt + manifest per slice), so those reads are recorded here as CONTROL
/// attempts with their own explicit cap ([maxControl]) and are never free:
/// every one reserves, is consumed at the raw sink, and is counted in
/// [controlCommitted]. The business limit is not enlarged.
class SliceSendBudget implements SendBudget {
  SliceSendBudget({
    required this.maxRequests,
    required this.deadline,
    this.maxControl = 8,
    int? maxTotal,
    DateTime Function()? clock,
  }) : maxTotal = maxTotal ?? maxRequests + maxControl,
       _clock = clock ?? DateTime.now;

  /// Business limit, control limit and their SUM. The sum is explicit: no mix
  /// of business + control attempts may exceed [maxTotal]. [deadline] is ONE
  /// whole-slice deadline that bounds business and control attempts alike.
  final int maxRequests, maxControl, maxTotal;
  final DateTime deadline;
  final DateTime Function() _clock;
  int committed = 0;
  int controlCommitted = 0;
  int _outstanding = 0, _outstandingControl = 0;
  int get outstanding => _outstanding + _outstandingControl;

  bool _expired() => _clock().toUtc().isAfter(deadline);

  @override
  Future<BudgetReservation?> reserve({bool control = false}) async {
    if (_expired()) return null;
    if (committed + controlCommitted + outstanding >= maxTotal) return null;
    if (control) {
      if (controlCommitted + _outstandingControl >= maxControl) return null;
      _outstandingControl++;
      return BudgetReservation._(
        () {
          _outstandingControl--;
          if (_expired() || controlCommitted >= maxControl) return false;
          controlCommitted++;
          return true;
        },
        () => _outstandingControl--,
        true,
      );
    }
    if (committed + _outstanding >= maxRequests) return null;
    _outstanding++;
    return BudgetReservation._(
      () {
        _outstanding--;
        if (_expired() || committed >= maxRequests) return false;
        committed++;
        return true;
      },
      () => _outstanding--,
      false,
    );
  }
}

/// Adapter for the legacy `Future<bool> sendGate` (the gate consumes on true;
/// it cannot refund).
class LegacySendGateBudget implements SendBudget {
  LegacySendGateBudget(this.gate);
  final Future<bool> Function() gate;
  @override
  Future<BudgetReservation?> reserve({bool control = false}) async =>
      await gate() ? BudgetReservation.unlimited() : null;
}

enum EgressKind {
  v3Envelope,
  manifestPage,
  manifestCommit,
  reconcile,
  received,
  v2Raw,
  readControl,
  authPrep,
  accountControl,
}

/// Closed route registry (exact strings, no prefix guessing). Unknown = error.
abstract final class RoutePolicy {
  static const _exact = <String, EgressKind>{
    'community-ingest-v3': EgressKind.v3Envelope,
    'community-ingest-v3/campaign/manifest': EgressKind.manifestPage,
    'community-ingest-v3/campaign/manifest/commit': EgressKind.manifestCommit,
    'community-ingest-v3/campaign/reconcile': EgressKind.reconcile,
    'community-ingest-v3/receipts': EgressKind.readControl,
    'community-ingest-v3/report-state': EgressKind.readControl,
    'community-ingest-v3/ownership-status': EgressKind.readControl,
    'community-ingest-v3/ownership-support-summary': EgressKind.readControl,
    'community-account/status': EgressKind.readControl,
    'community-account/binding-check': EgressKind.readControl,
    'community-account/account-change-check': EgressKind.readControl,
    'community-ingest': EgressKind.v2Raw,
    'community-ingest/manifest': EgressKind.readControl,
    'community-account/policy': EgressKind.accountControl,
    'community-account/consent': EgressKind.accountControl,
    'community-account/consent-revoke': EgressKind.accountControl,
    'community-account/connections': EgressKind.accountControl,
    'community-account/connections-rebind': EgressKind.accountControl,
    'community-account/connections-revoke': EgressKind.accountControl,
    'community-account/contributions-delete': EgressKind.accountControl,
    'community-account/account-change-finish': EgressKind.accountControl,
    'community-account/account-change-inquiry': EgressKind.accountControl,
    // AuthPreparation (Supabase auth): exact path + query, anonymous allowed.
    'auth/v1/token?grant_type=pkce': EgressKind.authPrep,
    'auth/v1/token?grant_type=id_token': EgressKind.authPrep,
    'auth/v1/token?grant_type=refresh_token': EgressKind.authPrep,
    'auth/v1/user': EgressKind.authPrep,
    'auth/v1/logout?scope=local': EgressKind.authPrep,
    'community-ingest-v3/attestation/nonce': EgressKind.authPrep,
    'community-ingest-v3/attestation/session': EgressKind.authPrep,
    // D290 신호 함수: 토큰(만료 무관) 또는 토큰 없이 연결 증명으로 묻는다.
    'community-kakao-unlink-check': EgressKind.authPrep,
  };

  static final _challengeReceived = RegExp(
    r'^community-ingest-v3/challenge/[0-9a-f-]{36}/received$',
  );

  static EgressKind? classify(String route) {
    final kind = _exact[route];
    if (kind != null) return kind;
    if (_challengeReceived.hasMatch(route)) return EgressKind.received;
    return null;
  }

  static Iterable<String> get registeredRoutes => _exact.keys;

  /// 이 경로의 429·503 은 그 함수만의 한도·사정이다(신호 함수의 주소별·전체 한도는
  /// 그 함수 전용 버킷, 503 은 "이 함수가 확인할 수 없음"). 서버 전체가 바쁘다는 뜻이
  /// 아니므로 공용 대기(업로드·상태 확인까지 멈춤)에 적지 않는다. 호출자가 자기 대기를 둔다.
  /// 공용 대기 **중에는** 이 경로도 보내지 않는다(입장은 같은 문을 지난다).
  static bool keepsOwnWait(String route) =>
      route == 'community-kakao-unlink-check';

  static bool requiresAppliedView(EgressKind k) => switch (k) {
    EgressKind.readControl ||
    EgressKind.authPrep ||
    EgressKind.accountControl => false,
    _ => true,
  };
}

/// Deeply immutable request as it was prepared.
class FrozenPacket {
  FrozenPacket({
    required this.kind,
    required this.route,
    required Map<String, Object?> body,
    this.compressed = false,
    this.preparationStamp,
    this.recovery = false,
    this.jsonEncoding = false,
    this.abortTrigger,
    this.followRedirects = true,
    this.method = 'POST',
    this.extraHeaders = const {},
    this.anonymous = false,
    this.notAfter,
  }) : body = _freeze(body) as Map<String, Object?>;

  /// Absolute deadline of the request's subject (e.g. a challenge's
  /// `expires_at`): re-checked synchronously in the final window.
  final DateTime? notAfter;

  /// GET/POST. A GET carries no body bytes.
  final String method;

  /// Fixed data headers (version headers, Accept...). Never Authorization.
  final Map<String, String> extraHeaders;

  /// Pre-login auth preparation: no bearer token is requested or sent.
  final bool anonymous;

  final EgressKind kind;
  final String route;
  final Map<String, Object?> body;
  final bool compressed;

  /// v2 raw uses plain `jsonEncode` bytes; every v3 route the canonical form.
  final bool jsonEncoding;

  /// Data, not a callback: the abort signal of an abortable request.
  final Future<void>? abortTrigger;
  final bool followRedirects;

  /// [AppliedView.publicationStamp] the body was prepared from (null: a stored
  /// body replayed by a later run — only its ACR is compared).
  final String? preparationStamp;

  /// Exact recovery of a possibly-submitted request (original bytes, digest
  /// unchanged). Set only by the durable delivery state, never by a caller flag
  /// of the transport; a never-submitted prepared body is NOT recovery.
  final bool recovery;

  String? get usedAcr {
    final v = body['account_control_revision'];
    return v is String ? v : null;
  }

  static Object? _freeze(Object? v) {
    if (v is Map) {
      return Map<String, Object?>.unmodifiable({
        for (final e in v.entries) '${e.key}': _freeze(e.value),
      });
    }
    if (v is List) return List<Object?>.unmodifiable(v.map(_freeze));
    return v;
  }
}

sealed class EgressVerdict {
  const EgressVerdict();
}

class MaySend extends EgressVerdict {
  const MaySend();
}

class HoldSend extends EgressVerdict {
  const HoldSend(this.code);
  final String code;
}

/// The prepared body no longer matches the applied view: rebuild outside (new
/// transport IDs), never patch the body here.
class NeedsRebuild extends EgressVerdict {
  const NeedsRebuild(this.code);
  final String code;
}

EgressVerdict evaluateRoute(
  OwnershipReadiness? readiness,
  FrozenPacket p, {
  required DateTime now,
}) {
  if (readiness == null) return const MaySend(); // no ownership gate at all
  // ReadControl / AuthPreparation: the reads that OBTAIN a snapshot must not
  // require one (no recursion); they still pass the same final boundary,
  // budget and identity checks.
  if (!RoutePolicy.requiresAppliedView(p.kind)) return const MaySend();
  switch (readiness) {
    case OwnershipUnknown():
      return const HoldSend('ownership_snapshot_pending');
    case OwnershipRefreshRequired():
      return const HoldSend('ownership_refresh_pending');
    case OwnershipBlockedReadiness():
      return const HoldSend('ownership_blocked');
    case OwnershipReady(:final view):
      if (!now.toUtc().isBefore(view.validityDeadline)) {
        return const HoldSend('ownership_snapshot_expired');
      }
      // The ONE exclusion test for every raw envelope: v3 and v2/v1 events.
      if (p.kind == EgressKind.v3Envelope || p.kind == EgressKind.v2Raw) {
        if (view.holdsAnyEvent(p.body['events'])) {
          return const HoldSend('ownership_excluded');
        }
      }
      if (p.recovery) return const MaySend();
      // v1/v2 raw envelopes carry the revision only from protocol 2 on.
      final carriesAcr =
          (p.kind != EgressKind.v2Raw && p.kind != EgressKind.received) ||
          p.body.containsKey('account_control_revision');
      if (carriesAcr && p.usedAcr != view.accountControlRevision) {
        return const NeedsRebuild('ownership_acr_changed');
      }
      if (p.preparationStamp != null &&
          p.preparationStamp != view.publicationStamp) {
        return const NeedsRebuild('ownership_view_changed');
      }
      return const MaySend();
  }
}

/// One-use token that only [OwnershipEgress.commitNow] can create.
class CommitPermit {
  CommitPermit._(this.route, this.digest, this.attempt, this.stamp);
  final String route, digest;
  final int attempt;
  final String? stamp;
  bool _used = false;
}

class PreparedAttempt {
  PreparedAttempt._(this.access, this.reservation, this.attempt, this.current);
  final String? access;
  final BudgetReservation reservation;
  final int attempt;

  /// The execution/credential context check of THIS attempt, re-run inside the
  /// publication window (after every fence/budget wait), before the
  /// synchronous commit (EM-P2-C).
  final Future<bool> Function() current;
}

/// The raw submission: the original response Future lives OUTSIDE the fence.
class Submission {
  Submission._(this.actualResponse, this.permit);

  /// Unwrapped header Future. A caller tracking a full HTTP lifetime must also
  /// include consumption/cancellation of the returned response body stream.
  final Future<http.StreamedResponse> actualResponse;

  /// Legacy caller view. Do not create an unused timed Future when a consumer
  /// needs actualResponse: its timeout would otherwise be an unhandled error.
  Future<http.StreamedResponse> get response =>
      actualResponse.timeout(const Duration(seconds: 30));
  final CommitPermit permit;
}

class OwnershipEgress {
  OwnershipEgress({
    required http.Client sink,
    required this.origin,
    required this.publicKey,
    this.readiness,
    this.fenceKey,
    this.budget,
    DateTime Function()? clock,
  }) : _sink = sink,
       _clock = clock ?? DateTime.now;

  final String origin, publicKey;
  final http.Client _sink;
  final Future<OwnershipReadiness> Function()? readiness;
  final String? fenceKey;
  SendBudget? budget;
  final DateTime Function() _clock;
  int _attempts = 0;

  PublicationFence? get _fence =>
      fenceKey == null ? null : PublicationFence.forDb(fenceKey!);

  static final Object budgetZoneKey = Object();

  /// Test hook: set while the raw sink is being entered. A spy underlying
  /// client asserts it is non-null (an entry without a permit fails the test).
  @visibleForTesting
  static CommitPermit? debugActivePermit;
  @visibleForTesting
  static final debugSubmitted = <CommitPermit>[];

  /// Off in production: the submission log is a test aid only (EM-P3-A).
  @visibleForTesting
  static bool debugRecordSubmissions = false;

  /// ALL asynchronous preparation of one attempt.
  Future<PreparedAttempt> prepareAttempt(
    FrozenPacket packet, {
    required Future<bool> Function() current,
    required Future<String?> Function({String? rejected}) token,
    String? rejected,
    Future<bool> Function()? windowCurrent,
  }) async {
    if (!await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    String? access;
    if (!packet.anonymous) {
      // Token HTTP (a refresh) is a real wire attempt of the SAME budget.
      final b0 = budget;
      access = await (b0 == null
          ? token(rejected: rejected)
          : runZoned(
              () => token(rejected: rejected),
              zoneValues: {budgetZoneKey: b0},
            ));
      if (access == null || !await current()) {
        throw const V3Failure('needs_auth', retryable: false);
      }
    } else if (!await current()) {
      throw const V3Failure('needs_auth', retryable: false);
    }
    BudgetReservation? reservation = BudgetReservation.unlimited();
    final b = budget;
    if (b != null) {
      reservation = await b.reserve(
        // Only the own-snapshot read is a CONTROL attempt (see SliceSendBudget).
        control:
            packet.route == 'community-ingest-v3/ownership-status' ||
            packet.kind == EgressKind.authPrep,
      );
      if (reservation == null) {
        throw const V3Failure('budget_exhausted', retryable: true);
      }
    }
    return PreparedAttempt._(
      access,
      reservation,
      ++_attempts,
      windowCurrent ?? current,
    );
  }

  /// Fence → current view → [commitNow]. Any refusal returns the reservation.
  Future<Submission> submit(
    FrozenPacket packet,
    PreparedAttempt prepared,
  ) async {
    var enteredCommit = false;
    try {
      final fence = _fence;
      Future<Submission> body() async {
        // Short, finished metadata reads INSIDE the window (no network, no
        // token, no signing): the execution context, then the applied view.
        final r = readiness == null ? null : await readiness!();
        // The LAST awaited step: the execution/credential context is checked
        // AFTER the final metadata read (720-P2-A), then commit synchronously.
        if (!await prepared.current()) {
          throw const V3Failure('context_mismatch', retryable: false);
        }
        enteredCommit = true;
        return commitNow(r, packet, prepared); // synchronous from here on
      }

      return await (fence == null ? body() : fence.exclusive(body));
    } catch (error) {
      prepared.reservation.cancel();
      if (!enteredCommit &&
          error is V3Failure &&
          error.code == 'ownership_fence_unavailable') {
        throw V3PreSubmitFailure(
          error.code,
          retryable: error.retryable,
          reason: error.reason,
          queueHold: error.queueHold,
          retryAfter: error.retryAfter,
        );
      }
      rethrow;
    }
  }

  /// SYNCHRONOUS: no `await`, no callback. See library doc.
  Submission commitNow(
    OwnershipReadiness? r,
    FrozenPacket packet,
    PreparedAttempt prepared,
  ) {
    final at = _clock();
    if (packet.notAfter != null && !at.toUtc().isBefore(packet.notAfter!)) {
      throw const V3Failure('request_expired', retryable: false);
    }
    final verdict = evaluateRoute(r, packet, now: at);
    switch (verdict) {
      case HoldSend(:final code):
        throw V3PreSubmitFailure(
          'ownership_blocked',
          retryable: false,
          queueHold: true,
          reason: code,
          retryAfter: const Duration(seconds: 60),
        );
      case NeedsRebuild(:final code):
        throw V3PreSubmitRebuild(code);
      case MaySend():
        break;
    }
    final isGet = packet.method == 'GET';
    final String path = packet.route.startsWith('auth/')
        ? '$origin/${packet.route}'
        : '$origin/functions/v1/${packet.route}';
    final uri = Uri.parse(path);
    final List<int> plain = isGet
        ? const <int>[]
        : utf8.encode(
            packet.jsonEncoding
                ? jsonEncode(packet.body)
                : canonicalV3(packet.body),
          );
    if (plain.length > 3 * 1024 * 1024) {
      throw const V3Failure('envelope_too_large', retryable: false);
    }
    final bytes = packet.compressed ? gzip.encode(plain) : plain;
    final http.Request request =
        (packet.abortTrigger == null
              ? http.Request(packet.method, uri)
              : http.AbortableRequest(
                  packet.method,
                  uri,
                  abortTrigger: packet.abortTrigger,
                ))
          ..followRedirects = packet.followRedirects
          ..headers.addAll({
            if (prepared.access != null)
              'Authorization': 'Bearer ${prepared.access}',
            'apikey': publicKey,
            if (!isGet) 'Content-Type': 'application/json',
            ...packet.extraHeaders,
            if (packet.compressed) 'Content-Encoding': 'gzip',
          });
    if (!isGet) request.bodyBytes = bytes;
    if (!prepared.reservation.consume()) {
      throw const V3Failure('budget_exhausted', retryable: true);
    }
    final permit = CommitPermit._(
      packet.route,
      sha256.convert(plain).toString(),
      prepared.attempt,
      r is OwnershipReady ? r.view.publicationStamp : null,
    );
    return Submission._(_enterSink(permit, request), permit);
  }

  Future<http.StreamedResponse> _enterSink(
    CommitPermit permit,
    http.Request request,
  ) {
    assert(!permit._used);
    permit._used = true;
    debugActivePermit = permit;
    if (debugRecordSubmissions) debugSubmitted.add(permit);
    try {
      return _sink.send(request);
    } finally {
      debugActivePermit = null;
    }
  }
}
