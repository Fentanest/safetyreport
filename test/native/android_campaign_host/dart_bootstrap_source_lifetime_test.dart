// Retained R8 request/actual/proof semantics use the typed public source APIs.
// No obsolete requestRecord slot or v1 request map is manufactured.
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import '../../support/auth_product_host_fixture.dart';
import '../../community/auth/auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'original bootstrap intent retires before actual I/O, owned proof waits for raw end',
    () async {
      final native = await AuthProductHostFixture.createUnbound();
      final store = FenceFixture();
      await store.open();
      await store.store.setMeta(
        'db_incarnation',
        AuthProductHostFixture.dbUuid,
      );
      final broker = OwnershipBroker();
      final held = Completer<void>(), delivered = Completer<void>();
      final io = Completer<void>(), ioEnd = Completer<void>();
      var first = true, opens = 0, finishCalls = 0;
      final client = CampaignControlClient(
        (method, args) async {
          if (method == 'finishOwnedScope') finishCalls++;
          final reply = await native.host.invoke(method, args);
          if (method == 'executeRequest' && first) {
            first = false;
            held.complete();
            await delivered.future;
          }
          return reply;
        },
        broker: broker,
        newRequestId: controlV2NewNonce,
      );
      try {
        final bootstrap = AuthControlBootstrap(
          client: client,
          newId: controlV2NewNonce,
          bootstrapDb: () async {
            opens++;
            final original = await store.store.meta('db_incarnation');
            io.complete();
            await ioEnd.future;
            return original!;
          },
        ).run(endCapabilityOnFailure: true);
        await held.future;
        final snapshot = client.transport.pendingIntents;
        expect(snapshot, hasLength(1));
        final original = snapshot.single;
        expect(original.method, 'beginBootstrap');
        expect(original.retired, false);
        expect(original.requestId, isNotNull);
        expect(opens, 0);
        expect(() => snapshot.clear(), throwsUnsupportedError);
        delivered.complete();
        await io.future;
        expect(original.retired, true);
        expect(client.transport.pendingIntents, isEmpty);
        expect(snapshot.single, same(original));
        var finished = false;
        final completion = broker.prepareOwnedCompletion(
          broker.nativeCompletionBinding,
        )..then((_) => finished = true);
        // The source is still in runOwnedSource and real related I/O. A fresh
        // microtask barrier gives the collector an opportunity to expose a bug.
        await Future<void>(() {});
        expect(finished, false);
        expect(finishCalls, 0);
        ioEnd.complete();
        expect((await bootstrap).status, ControlBootstrapStatus.ran);
        final proof = await completion;
        expect(proof.state, OwnedCompletionState.ready);
        await client.transport.finishOwnedScope(proof.proof!);
        expect(finishCalls, 1);
        expect(opens, 1);
        expect((await native.host.command({'op': 'snapshot'}))['rootCount'], 0);
      } finally {
        if (!delivered.isCompleted) delivered.complete();
        if (!ioEnd.isCompleted) ioEnd.complete();
        await native.dispose();
        await store.close();
      }
    },
  );
}
