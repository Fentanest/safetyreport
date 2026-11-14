// Typed v2 test harness. Real Kotlin host + real SQLite + typed client.
// No v1 FakeNative, no planner/outcome/scheduler rigs, no requestId remap.
//
// RETIRED (removed, do not resurrect — the products are gone):
// - CH.running/publishAt/firstDelivery (planner/outcome/delivery rigs)
// - startDriver (v1 client methods are gone; use executor.withDriver)
// - nativeControlRunner + _ControlReadOnly* (slice runner rig is gone;
//   enter through ControlExecutor/M1fAuthBusinessUnits instead)
// - runFixtureAuthUnit's M1fAuthWritePort import chain (lives in the
//   mid-migration auth_product_adapters; the same pattern is inlined in
//   test/native/android_campaign_host/dart_retained_requirements_*.dart)
// - FakeNative v1 protocol double (see fake_native.dart tombstone)
library;

import 'dart:io';

import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_ports.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../../support/control_v2_native_process.dart';

class FakeLock implements ProcessLifeLock {
  FakeLock([this.ok = true]);
  bool ok;
  @override
  Future<bool> tryAcquire() async => ok;
}

class FakeWm implements CampaignWorkPort {
  final calls = <String>[]; // 'get:<uuid>' / 'enqueue:<requestUuid>:<unique>:<delay>'
  final enqueued = <String, Map<String, Object?>>{};
  WorkObs Function(String uuid)? obsOf;
  bool failEnqueue = false;
  @override
  Future<WorkObs> getWorkInfo(String uuid) async {
    calls.add('get:$uuid');
    if (obsOf != null) return obsOf!(uuid);
    return enqueued.containsKey(uuid) ? WorkObs.enqueued : WorkObs.absent;
  }

  @override
  Future<void> enqueueKeep({
    required String requestUuid,
    required String uniqueName,
    required int delayMs,
    required Map<String, Object?> input,
  }) async {
    if (failEnqueue) throw StateError('wm down');
    calls.add('enqueue:$requestUuid:$uniqueName:$delayMs');
    enqueued.putIfAbsent(
      requestUuid,
      () => {'unique': uniqueName, 'delay': delayMs},
    );
  }

  int get enqueueCount => calls.where((c) => c.startsWith('enqueue:')).length;
}

/// Delivery-loss injector for retained tests: the real native reply is
/// received and committed first, then delivery alone is lost. Loss targets a
/// business method name (or any business when [loseBusiness] is empty) on one
/// transport RPC. No replies or expected states are fabricated.
final class V2LossyInvoke {
  V2LossyInvoke(this.host);
  final ControlV2NativeProcess host;
  final businessByNonce = <String, String>{};
  final loseBusiness = <String>{};
  String? loseMethod;
  int losses = 0;

  Future<Map<Object?, Object?>?> call(
    String method,
    Map<String, Object?> args,
  ) async {
    if (method == 'stageRequest') {
      final nonce = (args['ticket'] as Map)['intentNonce'] as String;
      businessByNonce[nonce] =
          (args['command'] as Map)['businessMethod'] as String;
    }
    final handle = (args['ticket'] ?? args['handle']) as Map?;
    final business = businessByNonce[handle?['intentNonce']];
    final result = await host.invoke(method, args);
    if (losses > 0 &&
        method == loseMethod &&
        (loseBusiness.isEmpty || loseBusiness.contains(business))) {
      losses--;
      throw StateError('delivery_lost_after_actual_native');
    }
    return result;
  }
}

/// Real-host fixture: temp dir + CommunityStore + typed client/broker/executor.
/// UUIDs are real v4 (the typed contract validates them; no 'dbA' fixtures).
class CH {
  CH._(this.dir, this.host)
    : path = '${dir.path}/community.db',
      loss = V2LossyInvoke(host) {
    broker = OwnershipBroker();
    client = CampaignControlClient(
      loss.call,
      newRequestId: controlV2NewNonce,
      broker: broker,
    );
    executor = ControlExecutor(
      control: client,
      newRequestId: controlV2NewNonce,
      broker: broker,
    );
  }
  final Directory dir;
  final String path;
  final ControlV2NativeProcess host;
  final V2LossyInvoke loss;
  late final OwnershipBroker broker;
  late final CampaignControlClient client;
  late final ControlExecutor executor;
  CommunityStore? store;

  /// Real v4 UUID fixture (typed contract `uuid` pattern).
  String req() => controlV2NewNonce();

  static Future<CH> create() async {
    sqfliteFfiInit();
    final executable = Platform.environment['SR_CONTROL_V2_HOST'];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError(
        'SR_CONTROL_V2_HOST must name the actual retained Kotlin host',
      );
    }
    final dir = await Directory.systemTemp.createTemp('control-v2-');
    final host = await ControlV2NativeProcess.start(executable);
    return CH._(dir, host);
  }

  Future<CommunityStore> openStore() async => store ??= await CommunityStore.open(
    path: path,
    factory: databaseFactoryFfi,
  );

  Future<Map<String, Object?>> snapshotRows() async =>
      ((await host.command({'op': 'snapshot'}))['rows'] as Map)
          .cast<String, Object?>();

  Future<void> dispose() async {
    if (store != null) {
      await CommunityStore.closeForTest(store!.path);
      store = null;
    }
    await host.close();
    await dir.delete(recursive: true);
  }
}
