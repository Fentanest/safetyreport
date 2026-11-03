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
import 'dart:io' show gzip;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../v3/canonical.dart';
import '../v3/client.dart' show V3Failure;
import 'applied_view.dart';

/// FIFO, non-reentrant async mutex shared by every publisher and sender of one
/// physical database (keyed by its incarnation) inside this isolate.
class PublicationFence {
  PublicationFence._();
  static final _byDb = <String, PublicationFence>{};
  factory PublicationFence.forDb(String dbKey) =>
      _byDb.putIfAbsent(dbKey, PublicationFence._);

  Future<void> _tail = Future<void>.value();

  /// Runs [body] alone. [body] must NOT wait on another fence user (no
  /// token/sign/network/other transitions inside) — callers prepare first.
  Future<T> exclusive<T>(Future<T> Function() body) {
    final done = Completer<void>();
    final previous = _tail;
    _tail = done.future;
    return previous.then((_) async {
      try {
        return await body();
      } finally {
        done.complete();
      }
    });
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
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;
  final int maxRequests, maxControl;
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
}

/// Closed route registry (exact strings, no prefix guessing). Unknown = error.
abstract final class RoutePolicy {
  static const _exact = <String, EgressKind>{
    'community-ingest-v3': EgressKind.v3Envelope,
    'community-ingest-v3/campaign/manifest': EgressKind.manifestPage,
    'community-ingest-v3/campaign/manifest/commit': EgressKind.manifestCommit,
    'community-ingest-v3/campaign/reconcile': EgressKind.reconcile,
    'community-ingest-v3/receipts': EgressKind.readControl,
    'community-ingest-v3/ownership-status': EgressKind.readControl,
    'community-ingest-v3/ownership-support-summary': EgressKind.readControl,
    'community-account/status': EgressKind.readControl,
    'community-ingest': EgressKind.v2Raw,
    'community-ingest-v3/attestation/nonce': EgressKind.authPrep,
    'community-ingest-v3/attestation/session': EgressKind.authPrep,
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

  static bool requiresAppliedView(EgressKind k) => switch (k) {
    EgressKind.readControl || EgressKind.authPrep => false,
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
  }) : body = _freeze(body) as Map<String, Object?>;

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
      if (p.kind == EgressKind.v3Envelope) {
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
  PreparedAttempt._(this.access, this.reservation, this.attempt);
  final String access;
  final BudgetReservation reservation;
  final int attempt;
}

/// The raw submission: the original response Future lives OUTSIDE the fence.
class Submission {
  Submission._(this.response, this.permit);
  final Future<http.StreamedResponse> response;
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

  /// Test hook: set while the raw sink is being entered. A spy underlying
  /// client asserts it is non-null (an entry without a permit fails the test).
  @visibleForTesting
  static CommitPermit? debugActivePermit;
  @visibleForTesting
  static final debugSubmitted = <CommitPermit>[];

  /// ALL asynchronous preparation of one attempt.
  Future<PreparedAttempt> prepareAttempt(
    FrozenPacket packet, {
    required Future<bool> Function() current,
    required Future<String?> Function({String? rejected}) token,
    String? rejected,
  }) async {
    if (!await current()) {
      throw const V3Failure('context_mismatch', retryable: false);
    }
    final access = await token(rejected: rejected);
    if (access == null || !await current()) {
      throw const V3Failure('needs_auth', retryable: false);
    }
    BudgetReservation? reservation = BudgetReservation.unlimited();
    final b = budget;
    if (b != null) {
      reservation = await b.reserve(
        // Only the own-snapshot read is a CONTROL attempt (see SliceSendBudget).
        control: packet.route == 'community-ingest-v3/ownership-status',
      );
      if (reservation == null) {
        throw const V3Failure('budget_exhausted', retryable: true);
      }
    }
    return PreparedAttempt._(access, reservation, ++_attempts);
  }

  /// Fence → current view → [commitNow]. Any refusal returns the reservation.
  Future<Submission> submit(
    FrozenPacket packet,
    PreparedAttempt prepared,
  ) async {
    try {
      final fence = _fence;
      Future<Submission> body() async {
        final r = readiness == null ? null : await readiness!();
        return commitNow(r, packet, prepared); // synchronous from here on
      }

      return await (fence == null ? body() : fence.exclusive(body));
    } catch (_) {
      prepared.reservation.cancel();
      rethrow;
    }
  }

  /// SYNCHRONOUS: no `await`, no callback. See library doc.
  Submission commitNow(
    OwnershipReadiness? r,
    FrozenPacket packet,
    PreparedAttempt prepared,
  ) {
    final verdict = evaluateRoute(r, packet, now: _clock());
    switch (verdict) {
      case HoldSend(:final code):
        throw V3Failure(
          'ownership_blocked',
          retryable: false,
          queueHold: true,
          reason: code,
          retryAfter: const Duration(seconds: 60),
        );
      case NeedsRebuild(:final code):
        throw V3Failure(
          'ownership_rebuild_required',
          retryable: true,
          reason: code,
        );
      case MaySend():
        break;
    }
    final plain = utf8.encode(
      packet.jsonEncoding ? jsonEncode(packet.body) : canonicalV3(packet.body),
    );
    if (plain.length > 3 * 1024 * 1024) {
      throw const V3Failure('envelope_too_large', retryable: false);
    }
    final bytes = packet.compressed ? gzip.encode(plain) : plain;
    final uri = Uri.parse('$origin/functions/v1/${packet.route}');
    final http.Request request =
        (packet.abortTrigger == null
              ? http.Request('POST', uri)
              : http.AbortableRequest(
                  'POST',
                  uri,
                  abortTrigger: packet.abortTrigger,
                ))
          ..followRedirects = packet.followRedirects
          ..headers.addAll({
            'Authorization': 'Bearer ${prepared.access}',
            'apikey': publicKey,
            'Content-Type': 'application/json',
            if (packet.compressed) 'Content-Encoding': 'gzip',
          })
          ..bodyBytes = bytes;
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
    debugSubmitted.add(permit);
    try {
      return _sink.send(request).timeout(const Duration(seconds: 30));
    } finally {
      debugActivePermit = null;
    }
  }
}
