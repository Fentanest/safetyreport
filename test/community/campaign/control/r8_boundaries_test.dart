// ignore_for_file: avoid_print
// R8 reviewer sequence; assertions retained. Imports use the r3-conformant repo fixture.
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_commit_fence.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/campaign/slice/auth_product_adapters.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'package:safetyreport/community/campaign/slice/slice_wiring.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'control_harness.dart';
import 'fake_native.dart';
import '../../auth/auth_fence_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CH h;
  late FakeNative native;
  late CampaignControlClient c;
  const channel = MethodChannel('com.fentanest.mysafetyreport/community_work');
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    CampaignSliceWiring.enabled = false;
    CampaignSliceWiring.invoker = null;
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    h = await CH.create();
    native = FakeNative(h);
    c = CampaignControlClient(native.invoke, newRequestId: h.req);
    await c.status();
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    CampaignSliceWiring.enabled = false;
    CampaignSliceWiring.invoker = null;
    AuthCommitFenceBindings.productBootstrap = null;
    AuthCommitFenceBindings.sessionTransitions = null;
    AuthCommitFenceBindings.businessUnits = null;
    await h.dispose();
  });
  Future<OperationRecord> driver() async {
    final r = await c.enterOrCoalesceDriver('dbA');
    expect(r.code, 'Reserved');
    return OwnershipBroker.engine.adoptReservation(
      r.data['handle'] as String,
      'dbA',
      OpKind.driver,
    )!;
  }

  Future<UnitOutcome<T>> runDriver<T>(
    OperationRecord op,
    Future<T> Function() body,
  ) => ControlExecutor(control: c, newRequestId: h.req).withReservedUnit<T>(
    handle: op.resourceId!,
    dbUuid: 'dbA',
    scope: null,
    isDriver: true,
    reserved: op,
    body: (_, _) => body(),
  );

  test(
    'R5 adapted setup: replay preserves original InUse and pending Future',
    () async {
      final root = await driver();
      final started = Completer<void>(), release = Completer<void>();
      late UnitFence uf;
      String? beginReq;
      var settled = false, secondBody = 0;
      final writer = ControlExecutor(
        control: c,
        newRequestId: () {
          final x = h.req();
          beginReq ??= x;
          return x;
        },
      );
      final running = runDriver(
        root,
        () async =>
            ControlExecutor(control: c, newRequestId: h.req).withUnit<void>(
              unit: 'U-M2',
              dbUuid: 'dbA',
              scope: null,
              parent: root.resourceId,
              body: (f, ch) async {
                uf = f;
                await writer.withWrite<void>(f, () async {
                  started.complete();
                  await release.future;
                  settled = true;
                });
              },
            ),
      );
      await started.future;
      try {
        var n = 0;
        final replay = ControlExecutor(
          control: c,
          newRequestId: () => n++ == 0 ? beginReq! : h.req(),
        );
        await replay.withWrite<void>(uf, () async {
          secondBody++;
        });
        final stop = await c.acquireStop(ownerId: 'owner', ttlMs: 5000);
        final d = await c.drain(
          barrierId: stop.data['barrierId'] as String,
          ownerId: 'owner',
          generation: stop.data['generation'] as int,
        );
        print(
          'ADAPTED_R5 settled=$settled body2=$secondBody inUse=${await h.count('permit', where: "state='inUse'")} drain=${d.code}',
        );
        expect(secondBody, 0);
        expect(settled, false);
        expect(await h.count('permit', where: "state='inUse'"), 1);
        expect(d.code, 'Timeout');
      } finally {
        release.complete();
        await running;
      }
    },
  );

  test(
    'A same-engine Busy bootstrap observation must not finish live original IO',
    () async {
      await h.dispose();
      h = await CH.createUnbound();
      native = FakeNative(h);
      var bootTaken = false, ioFinished = false;
      Future<Map<Object?, Object?>?> inv(
        String m,
        Map<String, Object?> a,
      ) async {
        if (m == 'beginBootstrap') {
          if (bootTaken) {
            return {'code': 'Busy', 'grant': false, 'replayed': false};
          }
          bootTaken = true;
          return {
            'code': 'Granted',
            'grant': true,
            'replayed': false,
            'capability': h.req(),
          };
        }
        return native.invoke(m, a);
      }

      c = CampaignControlClient(inv, newRequestId: h.req);
      final started = Completer<void>(), release = Completer<void>();
      final original = CampaignSliceRunner(
        client: c,
        units: [],
        dbUuid: () async => 'dbA',
        bootstrapDb: () async {
          started.complete();
          await release.future;
          ioFinished = true;
          return 'dbA';
        },
        wallMs: () => h.wall,
        newId: h.req,
      ).runBootstrap();
      await started.future;
      final messages = <Map>[];
      CampaignSliceWiring.enabled = true;
      CampaignSliceWiring.invoker = inv;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'ready') {
              return {
                'task': communityCampaignWakeTaskName,
                'run_id': 'same-engine-bootstrap',
                'campaignBootstrap': true,
              };
            }
            if (call.method == 'finish') messages.add(call.arguments as Map);
            return null;
          });
      try {
        await runFixedCommunityBackground();
        print('BOOT_OBSERVER originalFinished=$ioFinished messages=$messages');
        expect(ioFinished, false);
        expect(messages.where((m) => m['resourcesEnded'] == true), isEmpty);
      } finally {
        release.complete();
        await original;
      }
    },
  );

  test('B valid completed A proof must not finalize live B', () async {
    final a = await driver();
    await runDriver<int>(a, () async => 1);
    final proofA = OwnershipBroker.engine.quiescentDriverProof(a)!;
    final b = await driver();
    final started = Completer<void>(), release = Completer<void>();
    var actualEnded = false;
    final original = runDriver<int>(b, () async {
      started.complete();
      await release.future;
      actualEnded = true;
      return 2;
    });
    await started.future;
    Object? rejection;
    try {
      try {
        await c.finishDriverWithoutPlan(b.resourceId!, 'failed', proof: proofA);
      } catch (e) {
        rejection = e;
      }
      final state = await h.pstate(b.resourceId!);
      final stop = await c.acquireStop(ownerId: 'observer', ttlMs: 5000);
      final d = await c.drain(
        barrierId: stop.data['barrierId'] as String,
        ownerId: 'observer',
        generation: stop.data['generation'] as int,
      );
      print(
        'FOREIGN_PROOF A=${a.opId} B=${b.opId} ended=$actualEnded state=$state drain=${d.code} rejection=$rejection',
      );
      expect(actualEnded, false);
      expect(state, isNot('ended'));
      expect(d.code, isNot('Drained'));
    } finally {
      release.complete();
      await original;
    }
  });

  test(
    'B2 quiescent factory cannot certify pending driver DB read merely because no children',
    () async {
      final b = await driver();
      final started = Completer<void>(), release = Completer<void>();
      final original = runDriver<int>(b, () async {
        started.complete();
        await release.future;
        return 2;
      });
      await started.future;
      try {
        expect(
          OwnershipBroker.engine.quiescentDriverProof(b),
          isNull,
          reason:
              'actual work phase is pending, not just an outer finalize RPC',
        );
      } finally {
        release.complete();
        await original;
      }
    },
  );

  test(
    'C malformed replay flag must reach strict decoder without being coerced to false',
    () async {
      Future<Map<Object?, Object?>?> inv(
        String m,
        Map<String, Object?> a,
      ) async {
        final r = await native.invoke(m, a);
        if (m == 'enterUnit' && r?['grant'] == true) {
          r!['replayed'] = 'not-a-bool';
        }
        return r;
      }

      c = CampaignControlClient(inv, newRequestId: h.req);
      await c.status();
      final root = await driver();
      var body = 0;
      await runDriver<int>(root, () async => ++body);
      print('WIRE_TYPE body=$body');
      expect(body, 0);
    },
  );

  test(
    'D finish transport failure must retain same-session retry authority',
    () async {
      final broker = OwnershipBroker.engine;
      final s = broker.bindWorkerSession(WorkerMode.bootstrap)!
        ..bootstrapEmptyScope = true;
      final result = OwnedTerminal('deferred', broker.completionProof(s)!);
      var calls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'finish' && ++calls == 1) {
              throw PlatformException(
                code: 'Unavailable',
                message: 'before native processing',
              );
            }
            return null;
          });
      await sendWorkerFinish(channel, s, result);
      await sendWorkerFinish(channel, s, result);
      print('FINISH_RETRY calls=$calls finishSent=${s.finishSent}');
      expect(
        calls,
        2,
        reason:
            'lost confirmation is not Finished; retry must use original proof/session',
      );
    },
  );

  test(
    'gate2 default product entry must actually register productBootstrap',
    () async {
      expect(CampaignSliceWiring.enabled, false);
      registerM1fAuthProduct(openStore: () async => null);
      expect(AuthCommitFenceBindings.productBootstrap, isNotNull);
    },
  );

  test(
    'A2 product bootstrap must not open store before native capability/admission',
    () async {
      final f = FenceFixture();
      await f.open();
      await f.store.setMeta('db_incarnation', 'dbA');
      CampaignSliceWiring.enabled = true;
      CampaignSliceWiring.invoker = native.invoke;
      final started = Completer<void>(), release = Completer<void>();
      var openEnded = false;
      registerM1fAuthProduct(
        openStore: () async {
          started.complete();
          await release.future;
          openEnded = true;
          return f.store;
        },
      );
      final install = AuthCommitFenceBindings.productBootstrap!();
      await started.future;
      try {
        final stop = await c.acquireStop(ownerId: 'prepare', ttlMs: 5000);
        final d = await c.drain(
          barrierId: stop.data['barrierId'] as String,
          ownerId: 'prepare',
          generation: stop.data['generation'] as int,
        );
        print(
          'BOOT_OPEN pending=${!openEnded} participantCount=${await h.count('participant')} drain=${d.code}',
        );
        expect(openEnded, false);
        expect(d.code, isNot('Drained'));
      } finally {
        release.complete();
        await install;
        await f.close();
      }
    },
  );
}
