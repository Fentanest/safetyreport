// D221 RECOVERY-PLAN v2 §1.2-5 / Sol §5.1 (D1, Q-D1-1 (가)): the restricted continuation allocates the original
// bootstrap and the preparation driver/unit for native's recovery consumer (ControlRecoveryGate.checkTicket
// refuses any other owner). On the actual retained Kotlin host: with a given consumer every request of those
// allocations carries exactly it; without one, every caller keeps its fresh per-allocation consumer.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';

import '../../../support/control_v2_native_process.dart';
import '../../../support/fixture_first_bind.dart';

const _d = '30000000-0000-4000-8000-000000000002';
const _recoveryConsumer = '55555555-5555-4555-8555-555555555555';
const _authOperation = '77777777-7777-4777-8777-777777777777';

/// Every consumerOwner value anywhere in the request arguments (tickets, handles, commands).
void _collect(Object? value, Set<String> into) {
  if (value is Map) {
    for (final entry in value.entries) {
      if (entry.key == 'consumerOwner' && entry.value is String) {
        into.add(entry.value as String);
      }
      _collect(entry.value, into);
    }
  } else if (value is List) {
    for (final item in value) {
      _collect(item, into);
    }
  }
}

void main() {
  late ControlV2NativeProcess host;
  late Set<String> consumers;
  late CampaignControlClient client;

  setUp(() async {
    final executable = Platform.environment['SR_CONTROL_V2_HOST'];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError(
        'SR_CONTROL_V2_HOST must name actual retained Kotlin host',
      );
    }
    host = await ControlV2NativeProcess.start(executable);
    AuthControlSharing.bind(
      service: Object(),
      mayQueryServer: () async => true,
      isSharingActive: () async => true,
    );
    consumers = {};
    client = CampaignControlClient(
      (method, args) {
        _collect(args, consumers);
        return host.invoke(method, args);
      },
      newRequestId: controlV2NewNonce,
      broker: OwnershipBroker(),
    );
  });

  tearDown(() async {
    AuthControlSharing.unbind();
    await host.close();
  });

  Future<ControlBootstrapResult> bootstrap({String? consumerOwner}) =>
      AuthControlBootstrap(
        firstBind: FixtureFirstBind(),
        client: client,
        newId: controlV2NewNonce,
        consumerOwner: consumerOwner,
        bootstrapDb: () async => _d,
      ).run();

  Future<UnitOutcome<UnitOutcome<void>>> preparation({String? consumerOwner}) {
    final executor = ControlExecutor(
      control: client,
      newRequestId: controlV2NewNonce,
      consumerOwner: consumerOwner,
    );
    return executor.withDriver<UnitOutcome<void>>(
      dbUuid: _d,
      body: (driver, _) => executor.withUnit<void>(
        unit: 'U-C.local',
        dbUuid: _d,
        scope: null,
        parent: driver.handle,
        body: (_, _) async {},
      ),
    );
  }

  test(
    'a given consumer owns the bootstrap and the preparation driver/unit',
    () async {
      expect(
        (await bootstrap(consumerOwner: _recoveryConsumer)).reason,
        'BootstrapReady',
      );
      expect(consumers, {_recoveryConsumer});
      consumers.clear();
      final ran = await preparation(consumerOwner: _recoveryConsumer);
      expect(ran.didRun, isTrue);
      expect(ran.value!.didRun, isTrue);
      expect(consumers, {_recoveryConsumer});
    },
  );

  test(
    'without one each allocation keeps its own fresh consumer (unchanged)',
    () async {
      expect((await bootstrap()).reason, 'BootstrapReady');
      expect(consumers, hasLength(1));
      expect(consumers, isNot(contains(_recoveryConsumer)));
      final bootstrapConsumer = consumers.single;
      consumers.clear();
      final ran = await preparation();
      expect(ran.value!.didRun, isTrue);
      expect(consumers, hasLength(2), reason: 'driver and unit each fresh');
      expect(consumers, isNot(contains(bootstrapConsumer)));
      expect(consumers, isNot(contains(_recoveryConsumer)));
    },
  );

  Future<void> protectedEntry({String? recoveryConsumer}) async {
    final protection = M1fAuthProtection(
      client: client,
      recoveryConsumer: recoveryConsumer,
    );
    final grant = await protection.enterProtection(
      _d,
      AuthProtectionKind.communityPrepare,
      _authOperation,
    );
    await protection.runActual(grant, () async {});
    await protection.actualProtectedEnd(grant);
    await protection.releaseBarrier(grant);
  }

  test(
    'a given recovery consumer owns the original pending protected entry',
    () async {
      expect((await bootstrap()).reason, 'BootstrapReady');
      consumers.clear();
      await protectedEntry(recoveryConsumer: _recoveryConsumer);
      expect(consumers, {_recoveryConsumer});
    },
  );

  test(
    'without one the original auth operation is the consumer (unchanged)',
    () async {
      expect((await bootstrap()).reason, 'BootstrapReady');
      consumers.clear();
      await protectedEntry();
      expect(consumers, {_authOperation});
    },
  );
}
