// Native refuses ordinary use of a never-bound legacy family with BootstrapRequired until adoption is approved;
// the gateway turns to observe (Kotlin D265 table, CREATION-SCOPE §5.1 E6). Before correction E6 the code was
// outside the frozen error.code enum and this test failed with ControlV2ProtocolError(enum at $.code).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_recovery_types.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/legacy_adoption_gateway.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';

import '../../../support/auth_product_host_fixture.dart';

void main() {
  setUp(OwnershipBroker.resetEngineForTest);
  // A fresh host process, booted outside the case's 30 s window (see PrebootedAndroidChannelHosts).
  final hosts = PrebootedAndroidChannelHosts.register();

  test('empty control file: status BootstrapRequired → observe plan awaiting the source', () async {
    final fixture = await hosts.take();
    addTearDown(fixture.dispose);
    File('${fixture.host.directory.path}/campaign_control_v1.db').writeAsBytesSync(const []);
    await expectLater(
      fixture.client.transport.status(),
      throwsA(
        isA<ControlV2NativeError>()
            .having((e) => e.code, 'code', 'BootstrapRequired')
            .having((e) => e.accepted, 'accepted', false)
            .having((e) => e.retryable, 'retryable', false),
      ),
      reason: 'CREATION-SCOPE §5.1 E6: nothing was committed, not retried',
    );
    final opening = await openNativeLedger(fixture.client.transport);
    expect(opening, isA<NativeAdoptionRequired>());
    final observation = (opening as NativeAdoptionRequired).observation;
    expect(observation.phase, ControlRecoveryPhase.awaitingSource);
    expect(observation.origin, ControlRecoveryOrigin.none, reason: 'empty file plan: no legacy row');
  });
}
