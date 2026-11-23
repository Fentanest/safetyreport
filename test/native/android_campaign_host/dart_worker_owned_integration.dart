// Explicit actual Kotlin session/channel facade + production sole Dart encoder.
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/community/community_store.dart';
import 'package:safetyreport/services/owned_control_disposal.dart';
import 'package:safetyreport/services/worker_finish.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../../support/control_v2_native_process.dart';
import '../../support/fixture_first_bind.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ControlV2NativeProcess host;
  late OwnershipBroker broker;
  late WorkerSession worker;
  late CampaignControlClient client;
  late Directory directory;
  CommunityStore? store;
  var losses = 0, finishes = 0, readyCalls = 0, controlCalls = 0;
  final packets = <Map<String, Object?>>[];
  const channel = MethodChannel('com.fentanest.mysafetyreport/community_work');
  setUp(() async {
    final executable = Platform.environment['SR_CONTROL_V2_HOST'];
    if (executable == null || !File(executable).existsSync()) {
      throw StateError('actual native host required');
    }
    sqfliteFfiInit();
    host = await ControlV2NativeProcess.start(executable);
    await host.command({
      'op': 'new_session',
      'kind': 'worker',
      'task': 'community-upload-wake-v3',
    });
    broker = OwnershipBroker();
    client = CampaignControlClient(
      (method, args) {
        controlCalls++;
        return host.invoke(method, args);
      },
      broker: broker,
      newRequestId: controlV2NewNonce,
    );
    losses = 0;
    finishes = 0;
    readyCalls = 0;
    controlCalls = 0;
    packets.clear();
    directory = await Directory.systemTemp.createTemp('owned-worker-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'ready') readyCalls++;
          if (call.method == 'finish') {
            finishes++;
            packets.add(Map<String, Object?>.from(call.arguments as Map));
          }
          final reply = await host.command({
            'op': 'worker.${call.method}',
            if (call.arguments != null) 'args': call.arguments,
          });
          if (reply.containsKey('accepted') && reply.containsKey('retryable')) {
            throw PlatformException(
              code: reply['code'] as String,
              details: reply,
            );
          }
          if (call.method == 'finish' && losses > 0) {
            losses--;
            throw PlatformException(code: 'test_delivery_lost');
          }
          return reply;
        });
    broker.observeWorkerReady(
      (await channel.invokeMapMethod<String, Object?>('ready'))!,
    );
    worker = broker.bindWorkerSession(WorkerMode.legacy)!;
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    if (store != null) {
      await CommunityStore.closeForTest(store!.path);
      store = null;
    }
    await host.close();
    await directory.delete(recursive: true);
  });

  test(
    'sole encoder completes unused native worker with control DB/get zero',
    () async {
      final result = await sendWorkerFinish(
        channel,
        worker,
        const OwnedDispatchOutcome('not_eligible'),
        broker: broker,
      );
      expect(result, OwnedWorkerFinishState.sent);
      expect(worker.finishSent, isTrue);
      expect(packets, hasLength(1));
      expect(packets.single.containsKey('resourcesEnded'), isFalse);
      expect((packets.single['completion'] as Map)['control'], 'unused');
      expect(controlCalls, 0);
      expect((await host.command({'op': 'snapshot'}))['rows'], isNull);
      expect(
        host.directory.listSync().whereType<File>().where(
          (file) => file.path.endsWith('.db'),
        ),
        isEmpty,
      );
      await sendWorkerFinish(
        channel,
        worker,
        const OwnedDispatchOutcome('not_eligible'),
        broker: broker,
      );
      expect(finishes, 1);
    },
  );
  test(
    'sole encoder closes original used root and manager before matching native worker finish',
    () async {
      const uuid = '40000000-0000-4000-8000-000000000001';
      final boot = await AuthControlBootstrap(
        firstBind: FixtureFirstBind(),
        client: client,
        broker: broker,
        newId: controlV2NewNonce,
        bootstrapDb: () async {
          store = await CommunityStore.open(scopeRoot: '${'${directory.path}/community.db'}.scope',
            path: '${directory.path}/community.db',
            factory: databaseFactoryFfi,
          );
          await store!.setMeta('db_incarnation', uuid);
          return uuid;
        },
      ).run();
      expect(boot.status, ControlBootstrapStatus.ran);
      final result = await sendWorkerFinish(
        channel,
        worker,
        const OwnedDispatchOutcome('executed'),
        broker: broker,
      );
      expect(result, OwnedWorkerFinishState.sent);
      expect(store!.db.isOpen, isFalse);
      expect((packets.single['completion'] as Map)['control'], 'closed');
      expect((await host.command({'op': 'snapshot'}))['rootCount'], 0);
    },
  );
  test(
    'worker finish delivery loss reuses exact completion packet without redispatch or new ready',
    () async {
      losses = 2;
      expect(
        await sendWorkerFinish(
          channel,
          worker,
          const OwnedDispatchOutcome('not_eligible'),
          broker: broker,
        ),
        OwnedWorkerFinishState.sent,
      );
      expect(finishes, 3);
      expect(readyCalls, 2);
      expect(packets[1], packets[0]);
      expect(packets[2], packets[0]);
      expect(controlCalls, 0);
    },
  );
  test(
    'a failed raw extra close is visible and never makes a positive finish',
    () async {
      final failure = StateError('original_extra_close');
      await expectLater(
        sendWorkerFinish(
          channel,
          worker,
          const OwnedDispatchOutcome('not_eligible'),
          broker: broker,
          closeDatabase: () async => throw failure,
        ),
        throwsA(same(failure)),
      );
      expect(finishes, 0);
      expect(worker.finishPhase, WorkerFinishPhase.finishPending);
      expect(controlCalls, 0);
    },
  );
  test('observer cannot finish original worker or close its source', () async {
    expect(
      await sendWorkerFinish(
        channel,
        worker,
        const Observed('other'),
        broker: broker,
      ),
      OwnedWorkerFinishState.observer,
    );
    expect(finishes, 0);
    expect(readyCalls, 1);
    expect(controlCalls, 0);
    expect(worker.finishPhase, WorkerFinishPhase.active);
  });
  test(
    'foreground unused disposal is awaited without creating any control attachment',
    () async {
      final plain = OwnershipBroker();
      var calls = 0;
      plain.controlTransport(
        invoke: (method, args) async {
          calls++;
          throw StateError('forbidden');
        },
      );
      final result = await closeOwnedControlBeforeEngineDisposal(broker: plain);
      expect(result.complete, isTrue);
      expect(result.proof, isNull);
      expect(calls, 0);
      await expectLater(
        plain.controlTransport().status(),
        throwsA(isA<ControlV2Wait>()),
      );
      expect(calls, 0);
    },
  );
}
