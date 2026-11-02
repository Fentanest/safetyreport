// ignore_for_file: avoid_print
// R8 reviewer sequence; assertions retained. Imports use the r3-conformant repo fixture.
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import '../../auth/auth_fence_fixture.dart';
import 'control_harness.dart';
import 'fake_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'E auth enter replay observation must retain original write owner and allow its actual close',
    () async {
      OwnershipBroker.resetEngineForTest();
      AuthCommitFenceBindings.productBootstrap = null;
      AuthCommitFenceBindings.sessionTransitions = null;
      AuthCommitFenceBindings.businessUnits = null;
      final f = FenceFixture();
      await f.open();
      final h = await CH.createUnbound();
      final native = FakeNative(h);
      String? permit, enterRequest;
      AuthNativeWritePort? port;
      CampaignSliceWiring.enabled = true;
      CampaignSliceWiring.invoker = (m, a) async {
        if (m == 'enterWrite') {
          permit ??= a['permitId'] as String;
          enterRequest ??= a['requestId'] as String;
        }
        return native.invoke(m, a);
      };
      registerM1fAuthProduct(openStore: () async => f.store);
      await AuthProductLifecycle.ensureInstalled();
      final units = AuthCommitFenceBindings.businessUnits!;
      final fence = AuthCommitFence(store: f.store, dbUuid: 'db-1');
      final started = Completer<void>(), release = Completer<void>();
      var actualEnded = false;
      Object? flowError;
      final flow = units
          .withUnit<void>('db-1', (e) async {
            port = e.port;
            final ticket = await f.ticket(e);
            await fence.withAuthWrite(
              ticket: ticket,
              action: (tx, w) async {
                started.complete();
                await release.future;
                await f.put(tx, 'after');
                actualEnded = true;
              },
            );
          })
          .then<void>(
            (_) {},
            onError: (Object e) {
              flowError = e;
            },
          );
      await started.future;
      final before = OwnershipBroker.engine.active(permit!);
      try {
        final seen = await port!.enterWrite(permit!, enterRequest!);
        final after = OwnershipBroker.engine.active(permit!);
        print(
          'AUTH_OBSERVE grant=${seen.grant} replay=${seen.replayed} actualEnded=$actualEnded ownerBefore=${before?.opId} ownerAfter=${after?.opId}',
        );
        release.complete();
        await flow;
        final open = await h.count('permit', where: "state='inUse'");
        print(
          'AUTH_AFTER actualEnded=$actualEnded open=$open flowError=$flowError',
        );
        expect(
          identical(before, after),
          true,
          reason:
              'observation must not rewrite/remove the original owner record',
        );
        expect(open, 0);
        expect(flowError, isNull);
      } finally {
        if (!release.isCompleted) release.complete();
        await flow;
        CampaignSliceWiring.enabled = false;
        CampaignSliceWiring.invoker = null;
        AuthCommitFenceBindings.productBootstrap = null;
        AuthCommitFenceBindings.sessionTransitions = null;
        AuthCommitFenceBindings.businessUnits = null;
        await h.dispose();
        await f.close();
      }
    },
  );
}
