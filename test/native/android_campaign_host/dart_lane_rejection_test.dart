import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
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
          consume: (_, _) => ControlConsumption.observed,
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
          body: (_, _) async {
            bodies++;
          },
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
  test(
    'several work and settle rejections cannot wedge later product work',
    () async {
      OwnershipBroker.resetEngineForTest();
      final f = await AuthProductHostFixture.create();
      try {
        var cancellations = 0, bodies = 0;
        for (final method in [
          'beginBootstrap',
          'abandonWrite',
          'beginBootstrap',
          'actualTxnEnd',
        ]) {
          final intent = f.client.request(
            method: method,
            payload: switch (method) {
              'abandonWrite' => {'permitId': controlV2NewNonce()},
              'actualTxnEnd' => {'permitId': controlV2NewNonce()},
              _ => {},
            },
            consumerOwner: controlV2NewNonce(),
            consume: (_, _) => ControlConsumption.observed,
            onCancelled: (_) => cancellations++,
          );
          await expectLater(
            f.client.execute(intent),
            throwsA(
              isA<ControlError>().having(
                (e) => e.code,
                'code',
                method == 'beginBootstrap' ? 'InvalidTransition' : 'Foreign',
              ),
            ),
          );
          expect(intent.cancelled, true);
          expect(f.client.transport.pendingCount, 0);
        }
        await ControlExecutor(
          control: f.client,
          newRequestId: controlV2NewNonce,
        ).withDriver<void>(
          dbUuid: AuthProductHostFixture.dbUuid,
          body: (_, _) async {
            bodies++;
          },
        );
        expect((cancellations, bodies), (4, 1));
      } finally {
        await f.dispose();
      }
    },
  );

  test(
    'lost cancellation reply resumes original intent without another execute',
    () async {
      OwnershipBroker.resetEngineForTest();
      final f = await AuthProductHostFixture.create();
      try {
        var drop = true, executions = 0, cancellations = 0;
        final client = CampaignControlClient(
          (method, args) async {
            if (method == 'executeRequest') executions++;
            final reply = await f.host.invoke(method, args);
            if (method == 'cancelUnaccepted' && drop) {
              drop = false;
              throw StateError('cancel_reply_lost');
            }
            return reply;
          },
          broker: OwnershipBroker(),
          newRequestId: controlV2NewNonce,
        );
        final request = client.request(
          method: 'beginBootstrap',
          payload: {},
          consumerOwner: controlV2NewNonce(),
          consume: (_, _) => ControlConsumption.observed,
          onCancelled: (_) => cancellations++,
        );
        await expectLater(client.execute(request), throwsStateError);
        final id = request.requestId, nonce = request.nonce;
        expect(request.retired, false);
        await client.transport.retryPendingRequests();
        expect((request.requestId, request.nonce), (id, nonce));
        expect(
          (
            request.cancelled,
            executions,
            cancellations,
            client.transport.pendingCount,
          ),
          (true, 1, 1, 0),
        );
      } finally {
        await f.dispose();
      }
    },
  );
  test(
    'business Busy and Stopped results ACK normally without cancellation',
    () async {
      OwnershipBroker.resetEngineForTest();
      final f = await AuthProductHostFixture.create();
      try {
        var cancellations = 0, bodies = 0;
        final consumer = controlV2NewNonce();
        Map<String, Object?>? held;
        final stop = f.client.request(
          method: 'acquireStop',
          payload: {'ownerId': 'fixture-stop', 'ttlMs': 60000},
          consumerOwner: consumer,
          onCancelled: (_) => cancellations++,
          consume: (_, reply) {
            held = reply.data;
            return ControlConsumption.reservationOwned;
          },
        );
        expect((await f.client.execute(stop)).code, 'Held');
        final busy = f.client.request(
          method: 'acquireStop',
          payload: {'ownerId': 'other-stop', 'ttlMs': 60000},
          consumerOwner: controlV2NewNonce(),
          onCancelled: (_) => cancellations++,
          consume: (_, _) => ControlConsumption.observed,
        );
        expect((await f.client.execute(busy)).code, 'Busy');
        final skipped =
            await ControlExecutor(
              control: f.client,
              newRequestId: controlV2NewNonce,
            ).withDriver<void>(
              dbUuid: AuthProductHostFixture.dbUuid,
              body: (_, _) async {
                bodies++;
              },
            );
        expect(skipped.grant, 'Stopped');
        expect(f.client.transport.pendingCount, 0);
        final release = f.client.request(
          method: 'releaseStop',
          payload: {
            'barrierId': held!['barrierId'],
            'ownerId': 'fixture-stop',
            'generation': held!['generation'],
          },
          consumerOwner: consumer,
          onCancelled: (_) => cancellations++,
          consume: (_, _) => ControlConsumption.cleanupConfirmed,
        );
        expect((await f.client.execute(release)).code, 'Released');
        await ControlExecutor(
          control: f.client,
          newRequestId: controlV2NewNonce,
        ).withDriver<void>(
          dbUuid: AuthProductHostFixture.dbUuid,
          body: (_, _) async {
            bodies++;
          },
        );
        expect(
          (bodies, cancellations, f.client.transport.pendingCount),
          (1, 0, 0),
        );
      } finally {
        await f.dispose();
      }
    },
  );
}
