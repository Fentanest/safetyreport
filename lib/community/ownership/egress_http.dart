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
  SendBudget? budget,
}) async {
  final base = origin.replaceFirst(RegExp(r'/+$'), '');
  final cloud = CloudAvailability.shared;
  final probe = http.Request(packet.method, Uri.parse('$base/'));
  final pass = await cloud?.admit(probe);
  if (pass?.refusal != null) return pass!.refusal!;
  final egress = OwnershipEgress(
    sink: sink,
    origin: base,
    publicKey: publicKey,
    readiness: gate?.readiness,
    fenceKey: gate?.dbNamespace,
    budget: budget,
  );
  final prepared = await egress.prepareAttempt(
    packet,
    current: current ?? () async => true,
    token: ({rejected}) async => accessToken,
  );
  final submission = await egress.submit(packet, prepared);
  if (cloud == null || pass == null) return submission.response;
  return cloud.complete(pass, probe, () => submission.response);
}

Future<http.Response> sendViaEgress({
  required http.Client sink,
  required String origin,
  required String publicKey,
  required FrozenPacket packet,
  String? accessToken,
  OwnershipUploadGate? gate,
  Duration timeout = const Duration(seconds: 30),
}) => (() async => http.Response.fromStream(
  await sendStreamedViaEgress(
    sink: sink,
    origin: origin,
    publicKey: publicKey,
    packet: packet,
    accessToken: accessToken,
    gate: gate,
  ),
))().timeout(timeout);
