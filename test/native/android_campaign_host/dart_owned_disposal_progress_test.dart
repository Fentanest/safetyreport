import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/auth/auth_control_adapters.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/auth/auth_control_sharing.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/services/owned_control_disposal.dart';
import '../../support/auth_product_host_fixture.dart';
import '../../support/fixture_first_bind.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final stopped in [false, true]) {
    test(
      'foreground done waits for original cleanup progress, native stop=$stopped',
      () async {
        final native = await AuthProductHostFixture.createUnbound();
        final broker = OwnershipBroker();
        final methods = <String, String>{}, nonces = <String>{};
        var failRelease = false;
        final client = CampaignControlClient(
          (method, args) async {
            if (method == 'stageRequest') {
              methods[(args['ticket'] as Map)['intentNonce'] as String] =
                  (args['command'] as Map)['businessMethod'] as String;
            }
            final handle = args['handle'];
            if (method == 'executeRequest' &&
                handle is Map &&
                methods[handle['intentNonce']] == 'releaseStop') {
              nonces.add(handle['intentNonce'] as String);
              if (failRelease) {
                await native.host.command({
                  'op': 'inject_tx_failure',
                  'businessMethod': 'releaseStop',
                  'point': 'before_receipt',
                });
              }
            }
            return native.host.invoke(method, args);
          },
          broker: broker,
          newRequestId: controlV2NewNonce,
        );
        AuthControlSharing.bind(
          service: Object(),
          mayQueryServer: () async => true,
          isSharingActive: () async => true,
        );
        try {
          expect(
            (await AuthControlBootstrap(
              firstBind: FixtureFirstBind(),
              client: client,
              newId: controlV2NewNonce,
              bootstrapDb: () async => AuthProductHostFixture.dbUuid,
            ).run(endCapabilityOnFailure: true)).status,
            ControlBootstrapStatus.ran,
          );
          final protection = M1fAuthProtection(client: client, broker: broker);
          final grant = await protection.enterProtection(
            AuthProductHostFixture.dbUuid,
            AuthProtectionKind.communityPrepare,
            controlV2NewNonce(),
          );
          await protection.runActual(grant, () async {});
          await protection.actualProtectedEnd(grant);
          failRelease = true;
          await expectLater(
            protection.releaseBarrier(grant),
            throwsA(isA<ControlError>()),
          );
          final operation = beginOwnedControlDisposal(broker: broker);
          expect(beginOwnedControlDisposal(broker: broker), same(operation));
          final blocked = Completer<void>();
          var completed = false;
          operation.status.addListener(() {
            if (operation.status.value.stage ==
                    OwnedControlDisposalStage.blocked &&
                !blocked.isCompleted) {
              blocked.complete();
            }
          });
          unawaited(
            operation.done.then((_) {
              completed = true;
            }),
          );
          await blocked.future.timeout(const Duration(seconds: 10));
          expect(completed, false);
          expect(
            (await native.host.command({'op': 'snapshot'}))['rootCount'],
            1,
          );
          if (stopped) await native.host.command({'op': 'stop_admission'});
          failRelease = false;
          await protection.releaseBarrier(grant);
          expect(
            (await operation.done.timeout(
              const Duration(seconds: 10),
            )).complete,
            true,
          );
          expect(
            operation.status.value.stage,
            OwnedControlDisposalStage.complete,
          );
          expect(nonces, hasLength(1));
          expect(broker.pendingCleanups, isEmpty);
          expect(
            (await native.host.command({'op': 'snapshot'}))['rootCount'],
            0,
          );
        } finally {
          AuthControlSharing.unbind();
          await native.dispose();
        }
      },
    );
  }
  test(
    'single attempt does not repeat a lost foreground closure result by count',
    () async {
      final native = await AuthProductHostFixture.createUnbound();
      final broker = OwnershipBroker();
      var closures = 0, drop = true;
      final client = CampaignControlClient(
        (method, args) async {
          final reply = await native.host.invoke(method, args);
          if (method == 'finishOwnedScope') {
            closures++;
            if (drop) {
              drop = false;
              throw PlatformException(
                code: 'Unavailable',
                details: {
                  'code': 'Unavailable',
                  'accepted': null,
                  'retryable': true,
                },
              );
            }
          }
          return reply;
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
        final result = await closeOwnedControlBeforeEngineDisposal(
          broker: broker,
        );
        expect(result.complete, false);
        expect(closures, 1);
        // Native really closed the root. The pending delivery is NOT success;
        // 4.6 terminalResult will provide its actual committed reply later.
        expect((await native.host.command({'op': 'snapshot'}))['rootCount'], 0);
      } finally {
        await native.dispose();
      }
    },
  );
}
