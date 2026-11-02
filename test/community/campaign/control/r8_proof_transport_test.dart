import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_executor.dart';
import 'package:safetyreport/community/campaign/control/control_types.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/services/background_login_check.dart';
import 'package:safetyreport/community/campaign/slice/slice_runner.dart';
import 'control_harness.dart';
import 'fake_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late CH h;
  late CampaignControlClient c;
  late OwnershipBroker broker;
  setUp(() async {
    OwnershipBroker.resetEngineForTest();
    broker = OwnershipBroker.engine;
    h = await CH.create();
    c = CampaignControlClient(FakeNative(h).invoke, newRequestId: h.req);
    await c.status();
  });
  tearDown(() async => h.dispose());

  test(
    'bootstrap original request and actual slot exist while first native status is pending',
    () async {
      await h.dispose();
      h = await CH.createUnbound();
      final native = FakeNative(h);
      final started = Completer<void>(), release = Completer<void>();
      final request = h.req();
      final client = CampaignControlClient((m, a) async {
        if (m == 'status' && !started.isCompleted) {
          started.complete();
          await release.future;
        }
        return native.invoke(m, a);
      }, newRequestId: h.req);
      final running = CampaignSliceRunner(
        client: client,
        units: const [],
        dbUuid: () async => 'dbA',
        bootstrapDb: () async => 'dbA',
        wallMs: () => h.wall,
        newId: () => request,
      ).runBootstrap();
      await started.future;
      final record = broker.requestRecord(request)!;
      expect(record.method, 'beginBootstrap');
      expect(record.owner!.kind, OpKind.bootstrap);
      expect(record.owner!.actual, isNotNull);
      final session = broker.bindWorkerSession(WorkerMode.bootstrap)!
        ..bootstrapEmptyScope = true;
      expect(broker.completionProof(session), isNull);
      release.complete();
      expect((await running).reason, 'BootstrapReady');
      expect(identical(record, broker.requestRecord(request)), isTrue);
      expect(record.owner!.closed, isTrue);
    },
  );

  test('malformed status preserves already acquired native identity', () async {
    final native = FakeNative(h);
    var malformed = false;
    final client = CampaignControlClient((m, a) async {
      if (malformed && m == 'status') {
        return {
          'code': 'Ready',
          'grant': 'false',
          'ledgerEpoch': 'foreign',
          'processEpoch': 'foreign',
          'engineId': 'foreign',
        };
      }
      return native.invoke(m, a);
    }, newRequestId: h.req);
    await client.status();
    final epoch = client.ledgerEpoch, engine = client.engineId;
    malformed = true;
    expect((await client.status()).code, 'ProtocolUnknown');
    expect(client.ledgerEpoch, epoch);
    expect(client.engineId, engine);
  });

  test(
    'all finish encoders reject foreign and stale phase proofs before transport',
    () async {
      final a = broker.debugAdoptRunning('a', 'dbA', kind: OpKind.driver);
      final b = broker.debugAdoptRunning('b', 'dbA', kind: OpKind.driver);
      final pa = broker.quiescentDriverProof(a)!;
      final pb = broker.quiescentDriverProof(b)!;
      final started = Completer<void>(), release = Completer<void>();
      final phase = broker.runWork<void>(b, () async {
        started.complete();
        await release.future;
      });
      await started.future;
      for (final p in [pa, pb]) {
        await expectLater(
          Future.sync(() => c.finishDriverWithoutPlan('b', 'failed', proof: p)),
          throwsA(isA<ControlError>()),
        );
        await expectLater(
          c.finishDriverWithoutPlanIfStillLive(
            'b',
            'failed',
            h.req(),
            'dbA',
            proof: p,
          ),
          throwsA(isA<ControlError>()),
        );
        await expectLater(
          Future.sync(
            () => c.finishDriverWithPlan(
              handle: 'b',
              dbUuid: 'dbA',
              semantic: IntentSemantic.none,
              sampleNowMs: h.wall,
              sampleRevision: 0,
              proof: p,
            ),
          ),
          throwsA(isA<ControlError>()),
        );
      }
      expect(broker.quiescentDriverProof(b), isNull);
      release.complete();
      await phase;
      expect(
        broker.validatesDriverProof(pb, 'b'),
        isFalse,
        reason: 'completed new work still invalidates the old version',
      );
      final fresh = broker.quiescentDriverProof(b)!;
      expect(broker.validatesDriverProof(fresh, 'b'), isTrue);
      c.engineId = 'foreign-engine';
      await expectLater(
        Future.sync(
          () => c.finishDriverWithoutPlan('b', 'yield', proof: fresh),
        ),
        throwsA(isA<ControlError>()),
      );
    },
  );

  test(
    'finish unknown retains exact emission, blocks dispatcher, and retries after lost ack',
    () async {
      const channel = MethodChannel('r8.finish.retry');
      final messages = <Object?>[];
      final s = broker.bindWorkerSession(WorkerMode.bootstrap)!
        ..bootstrapEmptyScope = true;
      final proof = broker.completionProof(s)!;
      final result = OwnedTerminal('deferred', proof);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            messages.add(
              call.arguments,
            ); // model native receipt persisted, response lost
            if (messages.length == 1) {
              throw PlatformException(code: 'Unavailable');
            }
            return null;
          });
      try {
        await sendWorkerFinish(channel, s, result);
        expect(s.finishPhase, WorkerFinishPhase.finishPending);
        expect(broker.bindWorkerSession(WorkerMode.bootstrap), isNull);
        await sendWorkerFinish(channel, s, OwnedTerminal('executed', proof));
        expect(
          messages,
          hasLength(1),
          reason: 'cannot change logical completion payload',
        );
        await sendWorkerFinish(channel, s, result);
        expect(messages, hasLength(2));
        expect(messages[0], messages[1]);
        expect(s.finishPhase, WorkerFinishPhase.finished);
        await sendWorkerFinish(channel, s, result);
        expect(messages, hasLength(2));
      } finally {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      }
    },
  );

  test('unknown allocation prevents an empty bootstrap completion', () {
    final s = broker.bindWorkerSession(WorkerMode.bootstrap)!
      ..bootstrapEmptyScope = true;
    broker.recordRequest('beginBootstrap', 'request', {'protocol': 1});
    expect(broker.completionProof(s), isNull);
    expect(
      () => broker.recordRequest('beginWrite', 'request', {'protocol': 1}),
      throwsStateError,
    );
    broker.confirmRequest('request');
    expect(broker.completionProof(s), isNotNull);
  });

  test(
    'wire malformed types and method/code mismatch never invoke unit body',
    () async {
      for (final bad in <Map<Object?, Object?>>[
        {'code': 'Running', 'grant': true, 'replayed': 'false'},
        {'code': 'Running', 'grant': true, 'replayed': null},
        {'code': 'Running', 'grant': 'true'},
        {'code': 'InUse', 'grant': true},
        {'code': 'Reserved', 'grant': true},
        {'code': 'Running', 'grant': true, 'replayed': true},
        {'code': 'Running'},
      ]) {
        OwnershipBroker.resetEngineForTest();
        final fake = FakeNative(h);
        final client = CampaignControlClient(
          (m, a) async => m == 'enterUnit' ? bad : fake.invoke(m, a),
          newRequestId: h.req,
        );
        await client.status();
        var body = 0;
        final op = OwnershipBroker.engine.adoptReservation(
          h.req(),
          'dbA',
          OpKind.driver,
        )!;
        final result =
            await ControlExecutor(
              control: client,
              newRequestId: h.req,
            ).withReservedUnit<int>(
              handle: op.resourceId!,
              dbUuid: 'dbA',
              scope: null,
              isDriver: true,
              reserved: op,
              body: (_, _) async => ++body,
            );
        expect(body, 0);
        expect(result.didRun, false);
        expect(result.grant, 'ProtocolUnknown');
      }
    },
  );
}
