// recoverControl observe on the actual Android-channel host (real CampaignControl plugin): the CREATION-SCOPE §5
// adoption judgment reads the 4 native intake keys only from this original native observation, never from a
// caller bool. Kotlin legacy-adoption lane (b47a0763): the original audit is pinned at the first open and every
// later observe returns it, even on a published instance; a brand-new install (no control family at all) is not
// put into recovery. Gateway order is status → observe.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_gateway.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';

import '../../../support/auth_product_host_fixture.dart';

const _nativeKeys = {
  'nativeValidControlRow',
  'creatorReceipt',
  'activationTrace',
  'currentGenerationTrace',
};

void main() {
  setUp(OwnershipBroker.resetEngineForTest);
  // A fresh host process per case, booted outside the case's 30 s window (see PrebootedAndroidChannelHosts).
  final hosts = PrebootedAndroidChannelHosts.register();

  Future<AuthProductHostFixture> host() async {
    final fixture = await hosts.take();
    addTearDown(fixture.dispose);
    return fixture;
  }

  test('new install, status first: observe is idle with the pinned original intake (all absent)', () async {
    final fixture = await host();
    final status = await fixture.client.status();
    expect(status.code, isNot('BootstrapRequired'));
    final reply = await fixture.client.transport.observeRecovery();
    expect(reply.state, ControlRecoveryState.idle);
    final intake = reply.nativeIntake;
    expect(intake, isNotNull, reason: 'a published instance still returns the pinned first-open audit');
    expect(intake!.reads.keys.toSet(), _nativeKeys);
    expect(intake.reads.values.toSet(), {RecoveryIntakeReadStatus.absent});
  });

  test('new install: openNativeLedger opens the ledger (never bound), no adoption', () async {
    final fixture = await host();
    final opening = await openNativeLedger(fixture.client.transport);
    expect(opening, isA<NativeLedgerOpened>());
    expect((opening as NativeLedgerOpened).status['boundDbUuid'], isNull);
  });

  test('new install, observe first: no recovery, ordinary status still opens, same pinned intake', () async {
    final fixture = await host();
    final first = await fixture.client.transport.observeRecovery();
    expect(first.state, ControlRecoveryState.idle, reason: 'no control family at all is not a legacy input');
    final status = await fixture.client.status();
    expect(status.code, isNot('BootstrapRequired'));
    final again = await fixture.client.transport.observeRecovery();
    expect(again.nativeIntake!.reads, first.nativeIntake!.reads, reason: 'the pin never changes');
  });
}
