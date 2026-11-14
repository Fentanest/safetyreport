import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import '../../support/auth_product_host_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'confirmed rejection cancels through original consumer and frees the lane',
    () async {
      OwnershipBroker.resetEngineForTest();
      final f = await AuthProductHostFixture.create();
      try {
        var cancellations = 0, bodies = 0;
        final bad = f.client.request(
          method: 'beginBootstrap',
          payload: {},
          consumerOwner: controlV2NewNonce(),
          consume: (_, __) => ControlConsumption.observed,
          onCancelled: (_) {
            cancellations++;
          },
        );
        await expectLater(f.client.execute(bad), throwsA(isA<ControlError>()));
        expect(bad.retired, true);
        expect(cancellations, 1);
        await ControlExecutor(
          control: f.client,
          newRequestId: controlV2NewNonce,
        ).withDriver<void>(
          dbUuid: AuthProductHostFixture.dbUuid,
          body: (_, __) async {
            bodies++;
          },
        );
        print(
          'FACT ' +
              jsonEncode({
                'explicitCancellation': cancellations,
                'sameProcessNextBody': bodies,
                'pending': f.client.transport.pendingCount,
              }),
        );
        expect(
          (cancellations, bodies, f.client.transport.pendingCount),
          (1, 1, 0),
        );
      } finally {
        await f.dispose();
      }
    },
  );
}
