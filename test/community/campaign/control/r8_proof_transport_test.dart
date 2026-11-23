// R8 wire requirement: typed ProtocolUnknown, body0, original intent retained.
// Old v1 request/actual slot syntax is preserved in _retained_requirements;
// actual original-source slots are asserted in dart_bootstrap_source_lifetime_test.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import '../../../support/auth_product_host_fixture.dart';
import '../../../support/fixture_first_bind.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final badValues = <Map<String, Object?>>[
    {'code': 'Running', 'grant': true, 'replayed': 'false'},
    {'code': 'Running', 'grant': true, 'replayed': null},
    {'code': 'Running', 'grant': 'true'},
    {'code': 'InUse', 'grant': true},
    {'code': 'Reserved', 'grant': true},
    {'code': 'Running', 'grant': true, 'replayed': true},
    {'code': 'Running'},
  ];
  for (var index = 0; index < badValues.length; index++) {
    test(
      'typed malformed entry $index never runs a body and restores original lane',
      () async {
        final native = await AuthProductHostFixture.createUnbound();
        final broker = OwnershipBroker();
        var forging = false, bodies = 0;
        final methods = <String, String>{};
        String? handle;
        final client = CampaignControlClient(
          (method, args) async {
            if (method == 'stageRequest') {
              methods[(args['ticket'] as Map)['intentNonce'] as String] =
                  (args['command'] as Map)['businessMethod'] as String;
            }
            final result = await native.host.invoke(method, args);
            final nonce =
                ((args['ticket'] ?? args['handle']) as Map?)?['intentNonce'];
            if (forging &&
                methods[nonce] == 'enterUnit' &&
                (method == 'executeRequest' || method == 'resolveRequest')) {
              final envelope = Map<String, Object?>.from(result!);
              final inner = Map<String, Object?>.from(envelope['reply'] as Map);
              return {
                ...envelope,
                'reply': {...inner, 'result': badValues[index]},
              };
            }
            if (method == 'executeRequest' &&
                methods[nonce] == 'enterOrCoalesceDriver') {
              final value = (result?['reply'] as Map?)?['result'] as Map?;
              handle = value?['handle'] as String?;
            }
            return result;
          },
          broker: broker,
          newRequestId: controlV2NewNonce,
        );
        try {
          await AuthControlBootstrap(
            firstBind: FixtureFirstBind(),
            client: client,
            newId: controlV2NewNonce,
            bootstrapDb: () async => AuthProductHostFixture.dbUuid,
          ).run(endCapabilityOnFailure: true);
          final executor = ControlExecutor(
            control: client,
            broker: broker,
            newRequestId: controlV2NewNonce,
          );
          forging = true;
          await expectLater(
            executor.withDriver<void>(
              dbUuid: AuthProductHostFixture.dbUuid,
              body: (_, _) async {
                bodies++;
              },
            ),
            throwsA(
              isA<ControlError>().having(
                (e) => e.code,
                'typed wire failure',
                'ProtocolUnknown',
              ),
            ),
          );
          expect(bodies, 0);
          final original = client.transport.pendingIntents.single;
          expect(original.method, 'enterUnit');
          final nonce = original.nonce;
          forging = false;
          await client.transport.retryPendingRequests();
          expect(original.nonce, nonce);
          expect(original.retired, true);
          final op = broker.active(handle)!;
          final next = client.request(
            method: 'heartbeat',
            payload: {'handle': handle},
            consumerOwner: op.consumerOwner!,
            consume: (_, _) => ControlConsumption.metadataRegistered,
          );
          expect((await client.execute(next)).code, 'Running');
          expect(await executor.closeParticipant(op, 'yield'), true);
          expect(
            (await native.host.command({'op': 'snapshot'}))['rows'],
            containsPair('participant', 0),
          );
          expect(client.transport.pendingCount, 0);
          expect(bodies, 0);
        } finally {
          await native.dispose();
        }
      },
    );
  }
}
