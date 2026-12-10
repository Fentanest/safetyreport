/// The one adapter every non-V3 caller uses to reach the network (D100): cloud
/// admission (cooldown / probe lease) -> [OwnershipEgress.prepareAttempt] ->
/// fenced synchronous submit -> cloud observation of the ALREADY submitted
/// response. The raw client is only ever handed to [OwnershipEgress]; callers
/// never keep a send/post of their own.
library;

import 'dart:async';

import 'package:http/http.dart' as http;

import '../cloud_availability.dart';
import 'send_coordinator.dart';
import 'upload_gate.dart';

Future<http.StreamedResponse> sendStreamedViaEgress({
  required http.Client sink,
  required String origin,
  required String publicKey,
  required FrozenPacket packet,
  String? accessToken,
  OwnershipUploadGate? gate,
  Future<bool> Function()? current,
  Future<bool> Function()? windowCurrent,
  SendBudget? budget,
  DateTime Function()? clock,
  void Function()? onSubmitted,
  bool Function()? cancelled,
  Duration? cancelTimeout,
}) async {
  bool isCancelled() => cancelled?.call() ?? false;
  if (isCancelled()) {
    throw TimeoutException('Pre-submit cancelled', cancelTimeout);
  }
  final base = origin.replaceFirst(RegExp(r'/+$'), '');
  final cloud = CloudAvailability.forEgress;
  final route = packet.route.startsWith('auth/')
      ? '$base/${packet.route}'
      : '$base/functions/v1/${packet.route}';
  final probe = http.Request(packet.method, Uri.parse(route));
  final pass = await cloud?.admit(probe);
  if (isCancelled()) {
    if (cloud != null && pass != null) await cloud.abandon(pass);
    throw TimeoutException('Pre-submit cancelled', cancelTimeout);
  }
  if (pass?.refusal != null) return pass!.refusal!;
  final egress = OwnershipEgress(
    sink: sink,
    origin: base,
    publicKey: publicKey,
    readiness: gate?.sendReadiness,
    fenceKey: gate?.dbNamespace,
    budget: budget ?? _zoneBudget(),
    clock: clock,
  );
  Future<bool> Function() guardCurrent(Future<bool> Function()? inner) {
    return () async {
      if (isCancelled()) return false;
      if (inner != null && !await inner()) return false;
      return !isCancelled();
    };
  }
  final Submission submission;
  try {
    final prepared = await egress.prepareAttempt(
      packet,
      current: guardCurrent(current),
      windowCurrent: windowCurrent == null ? null : guardCurrent(windowCurrent),
      token: ({rejected}) async => accessToken,
    );
    submission = await egress.submit(packet, prepared);
  } catch (_) {
    // Refused before the raw submission: return the admission (EM-P2-J).
    if (cloud != null && pass != null) await cloud.abandon(pass);
    rethrow;
  }
  // Observation only, AFTER the unchanged fenced submit entered the raw sink.
  // Refused admission/preparation never reaches this callback.
  try {
    onSubmitted?.call();
  } catch (_) {}
  if (cloud == null || pass == null) return submission.response;
  if (RoutePolicy.keepsOwnWait(packet.route)) {
    // 응답은 공용 대기에 적지 않는다. 잡았던 확인 잠금만 돌려준다.
    await cloud.abandon(pass);
    return submission.response;
  }
  return cloud.complete(pass, probe, () => submission.response);
}

/// The slice budget of the enclosing `prepareAttempt` (EM-P2-H): token/auth
/// HTTP that a token provider performs while a request is being prepared runs
/// in a zone that carries it, so it counts against the same wire total.
SendBudget? _zoneBudget() {
  final z = Zone.current[OwnershipEgress.budgetZoneKey];
  return z is SendBudget ? z : null;
}

Future<http.Response> sendViaEgress({
  required http.Client sink,
  required String origin,
  required String publicKey,
  required FrozenPacket packet,
  String? accessToken,
  OwnershipUploadGate? gate,
  Duration timeout = const Duration(seconds: 30),
  Duration? preSubmitTimeout,
  Future<bool> Function()? current,
  Future<bool> Function()? windowCurrent,
  DateTime Function()? clock,
  void Function()? onSubmitted,

  /// Receives the ACTUAL in-flight request Future (no [timeout] applied): a
  /// logical timeout must not make the caller forget the real wire read (D77
  /// actual-completion tracking). The returned Future is the timed view of it.
  void Function(Future<http.Response> actual)? onActual,
}) {
  final result = Completer<http.Response>();
  final submitLimit =
      preSubmitTimeout ??
      (timeout > const Duration(seconds: 30)
          ? timeout
          : const Duration(seconds: 30));
  var submitted = false;
  var preSubmitTimedOut = false;
  Timer? preSubmitTimer;
  Timer? responseTimer;

  void startResponseTimeout() {
    if (result.isCompleted || responseTimer != null) return;
    responseTimer = Timer(timeout, () {
      if (!result.isCompleted) {
        result.completeError(
          TimeoutException('Future not completed', timeout),
        );
      }
    });
  }

  preSubmitTimer = Timer(submitLimit, () {
    if (submitted || result.isCompleted) return;
    preSubmitTimedOut = true;
    result.completeError(
      TimeoutException('Pre-submit not completed', submitLimit),
    );
  });

  final actual = (() async => http.Response.fromStream(
    await sendStreamedViaEgress(
      sink: sink,
      origin: origin,
      publicKey: publicKey,
      packet: packet,
      accessToken: accessToken,
      gate: gate,
      current: current,
      windowCurrent: windowCurrent,
      clock: clock,
      cancelled: () => preSubmitTimedOut,
      cancelTimeout: submitLimit,
      // Start the response timeout only after pre-submit (cloud.admit,
      // prepareAttempt, fenced submit) and onSubmitted observation finish.
      // Early refusals/errors complete `actual` directly without waiting for
      // `timeout`.
      onSubmitted: () {
        submitted = true;
        preSubmitTimer?.cancel();
        try {
          onSubmitted?.call();
        } finally {
          startResponseTimeout();
        }
      },
    ),
  ))();
  onActual?.call(actual);
  actual.then(
    (response) {
      preSubmitTimer?.cancel();
      responseTimer?.cancel();
      if (!result.isCompleted) result.complete(response);
    },
    onError: (Object error, StackTrace stackTrace) {
      preSubmitTimer?.cancel();
      responseTimer?.cancel();
      if (!result.isCompleted) result.completeError(error, stackTrace);
    },
  );
  return result.future;
}
