// Retained common auth/write/protection transport. All mutations use typed v2
// intents with the original synchronous consumer; no protocol1 mutation path.
library;

import 'package:flutter/services.dart';
import '../../diagnostics/runtime_diagnostics.dart';
import 'control_ports.dart' show CampaignRequestPort;
import 'control_types.dart';
import 'control_v2_codec.dart';
import 'control_v2_transport.dart';
import 'ownership.dart';

const campaignControlChannelName = campaignControlV2ChannelName;
typedef ControlInvoker = ControlV2Invoker;
ControlInvoker methodChannelInvoker([MethodChannel? channel]) =>
    controlV2MethodChannelInvoker(channel);

class ControlError implements Exception {
  ControlError(this.code, [this.message]) : accepted = null, retryable = null;
  ControlError.native(this.code, {this.accepted, this.retryable})
    : message = null;
  final String code;
  final String? message;
  final bool? accepted, retryable;
  @override
  String toString() => 'ControlError($code)';
}

class ControlReply {
  ControlReply(this.code, this.grant, this.replayed, this.data);
  final String code;
  final bool grant, replayed;
  final Map<String, Object?> data;
  Res toRes() => Res(code, data);
}

class CampaignControlClient implements CampaignRequestPort {
  CampaignControlClient(
    ControlInvoker invoke, {
    required this.newRequestId,
    OwnershipBroker? broker,
    ControlV2Invoker? v2Invoke,
  }) : broker = broker ?? OwnershipBroker.engine,
       _invoke = v2Invoke ?? invoke;
  final OwnershipBroker broker;
  final ControlV2Invoker _invoke;

  /// Used only to create fresh intent nonces/consumer UUIDs. It never maps an
  /// external UUID to a request sequence or issues native resource authority.
  final String Function() newRequestId;
  ControlV2Transport get transport =>
      broker.controlTransport(invoke: _invoke, newNonce: newRequestId);
  String? ledgerEpoch, processEpoch, engineId;

  @override
  ControlRequestIntent request({
    required String method,
    required Map<String, Object?> payload,
    required String consumerOwner,
    required ControlV2Reducer consume,
    void Function(ControlRequestIntent)? onCancelled,
  }) => transport.intent(
    method: method,
    payload: payload,
    consumerOwner: consumerOwner,
    consume: consume,
    onCancelled: onCancelled,
  );

  /// D240 `purpose:"bootstrap"` intent for the original bootstrap gateway's
  /// beginBootstrap/bootstrapDbVerified/bootstrapActualEnd only. Every other
  /// caller uses [request], whose ticket is UNKNOWN (purpose absent).
  ControlRequestIntent requestBootstrap({
    required String method,
    required Map<String, Object?> payload,
    required String consumerOwner,
    required ControlV2Reducer consume,
    void Function(ControlRequestIntent)? onCancelled,
  }) => transport.bootstrapIntent(
    method: method,
    payload: payload,
    consumerOwner: consumerOwner,
    consume: consume,
    onCancelled: onCancelled,
  );

  @override
  Future<ControlV2Result> executeRequest(ControlRequestIntent request) async {
    try {
      return await transport.executeOwned(request);
    } on ControlV2NativeError catch (error) {
      throw ControlError.native(
        error.code,
        accepted: error.accepted,
        retryable: error.retryable,
      );
    } on ControlV2ProtocolError catch (error) {
      throw ControlError('ProtocolUnknown', error.rule);
    } on ControlV2Wait catch (error) {
      throw ControlError('Unavailable', error.reason);
    } on PlatformException catch (error) {
      throw ControlError(error.code, error.message);
    }
  }

  Future<ControlReply> execute(ControlRequestIntent request) async {
    final reply = await executeRequest(request);
    return ControlReply(reply.code, reply.grant, reply.replayed, reply.data);
  }

  Future<ControlReply> status() async {
    try {
      final raw = await transport.status();
      ledgerEpoch = raw['ledgerEpoch'] as String;
      processEpoch = raw['processEpoch'] as String;
      engineId = raw['engineId'] as String;
      broker.nativeIdentity = Map.unmodifiable({
        'ledgerEpoch': ledgerEpoch,
        'processEpoch': processEpoch,
        'engineId': engineId,
      });
      RuntimeDiagnostics.nativeSnapshot(raw);
      return ControlReply(raw['code'] as String, false, false, raw);
    } on ControlV2NativeError catch (error) {
      throw ControlError.native(
        error.code,
        accepted: error.accepted,
        retryable: error.retryable,
      );
    } on ControlV2ProtocolError catch (error) {
      throw ControlError('ProtocolUnknown', error.rule);
    } on ControlV2Wait catch (error) {
      throw ControlError('Unavailable', error.reason);
    } on PlatformException catch (error) {
      throw ControlError(error.code, error.message);
    }
  }
}
