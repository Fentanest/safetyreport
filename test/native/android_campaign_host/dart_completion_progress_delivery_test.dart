// Dart callback-consumer/codec fault tests with actual committed Kotlin replies.
// Event revisions/delivery faults are a TEST transport facade, not evidence that
// the native 4.6 mailbox/serial produces them. Its actual host supplement is separate.
import 'dart:async';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/auth/auth_control_bootstrap.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import 'package:safetyreport/services/owned_control_disposal.dart';
import 'package:safetyreport/services/worker_finish.dart';
import '../../support/auth_product_host_fixture.dart';
import 'package:safetyreport/community/diagnostics/runtime_diagnostics.dart';
import '../../support/fixture_first_bind.dart';

const _work = MethodChannel('com.fentanest.mysafetyreport/community_work');
const _codec = StandardMethodCodec();
Future<Map> _offer(Map<String, Object?> event) async {
  final done = Completer<Map>();
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(
        campaignControlV2ChannelName,
        _codec.encodeMethodCall(MethodCall('completionProgress', event)),
        (data) {
          try {
            done.complete((_codec.decodeEnvelope(data!) as Map));
          } catch (error, stack) {
            done.completeError(error, stack);
          }
        },
      );
  return done.future;
}

Map<String, Object?> _event(
  NativeCompletionBinding binding,
  int revision, {
  Map<String, Object?>? packet,
  Map<String, Object?>? reply,
  String? kind,
}) => {
  'kind': 'completionProgress',
  'protocol': 2,
  'sessionId': binding.sessionId,
  'engineId': binding.engineId,
  'runId': binding.runId,
  'revision': revision,
  if (reply != null)
    'terminalResult': {
      'completionKind': kind,
      'packetDigest': sha256
          .convert(utf8.encode(controlV2Canonical(packet)))
          .toString(),
      'reply': reply,
    },
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final records = <Map>[];
  setUp(() {
    records.clear();
    RuntimeDiagnostics.sink = (line) =>
        records.add(jsonDecode(line.substring('SR_U2 '.length)) as Map);
  });
  void matched(String method) {
    final rows = records
        .where((r) => r['event'] == 'channel' && r['method'] == method)
        .toList();
    final groups = <Object?, List<Map>>{};
    for (final row in rows) {
      groups.putIfAbsent(row['call'], () => []).add(row);
    }
    expect(groups, isNotEmpty);
    for (final pair in groups.values) {
      expect(pair, hasLength(2));
      expect(pair.first['stage'], 'call');
      expect(pair.last['stage'], anyOf('reply', 'error'));
    }
    final serialized = jsonEncode(records);
    for (final forbidden in [
      'packetDigest',
      'terminalResult',
      'sessionId',
      'completionId',
      'intentNonce',
      'capability',
    ]) {
      expect(serialized, isNot(contains(forbidden)));
    }
  }

  tearDown(() {
    RuntimeDiagnostics.sink = null;
    const MethodChannel(
      campaignControlV2ChannelName,
    ).setMethodCallHandler(null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_work, null);
  });
  for (final mode in [0, 1, 2]) {
    final lateError = mode == 1, rpcFirst = mode == 2;
    test(
      'foreground terminal event/RPC convergence mode=$mode dedupes receipt',
      () async {
        final native = await AuthProductHostFixture.createUnbound();
        final broker = OwnershipBroker();
        final seen = Completer<void>(),
            rpc = Completer<Map<Object?, Object?>?>();
        Map<String, Object?>? packet, reply;
        var closures = 0;
        final client = CampaignControlClient(
          (method, args) async {
            final result = await native.host.invoke(method, args);
            if (method == 'finishOwnedScope') {
              closures++;
              packet = Map.of(args);
              reply = Map<String, Object?>.from(result!);
              seen.complete();
              return rpc.future;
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
          final operation = beginOwnedControlDisposal(broker: broker);
          await seen.future.timeout(const Duration(seconds: 10));
          final event = _event(
            broker.nativeCompletionBinding!,
            2,
            packet: packet,
            reply: reply,
            kind: 'foreground',
          );
          expect(
            (await _offer({
              ...event,
              'sessionId': controlV2NewNonce(),
            }))['disposition'],
            'Ignored',
          );
          final badDigest = {
            ...event,
            'terminalResult': {
              ...(event['terminalResult'] as Map),
              'packetDigest': '0' * 64,
            },
          };
          await expectLater(
            _offer(badDigest),
            throwsA(isA<PlatformException>()),
          );
          final badId = {
            ...event,
            'terminalResult': {
              ...(event['terminalResult'] as Map),
              'reply': {...reply!, 'completionId': controlV2NewNonce()},
            },
          };
          await expectLater(_offer(badId), throwsA(isA<PlatformException>()));
          if (rpcFirst) {
            rpc.complete(reply);
            expect(
              (await operation.done.timeout(
                const Duration(seconds: 5),
              )).complete,
              true,
            );
          }
          final ack = await _offer(event).timeout(const Duration(seconds: 2));
          expect(ack['disposition'], rpcFirst ? 'ResultReceived' : 'Received');
          expect(
            rpc.isCompleted,
            rpcFirst,
            reason: 'handler never awaits native RPC',
          );
          expect(
            (await operation.done.timeout(const Duration(seconds: 5))).complete,
            true,
          );
          expect(client.transport.activeCallCount, 0);
          expect((await _offer(event))['disposition'], 'ResultReceived');
          expect((await _offer(event))['disposition'], 'ResultReceived');
          if (!rpc.isCompleted) {
            if (lateError) {
              rpc.completeError(PlatformException(code: 'Unavailable'));
            } else {
              rpc.complete(reply);
            }
          }
          await Future<void>(() {});
          expect(
            operation.status.value.stage,
            OwnedControlDisposalStage.complete,
          );
          expect(closures, 1);
          matched('finishOwnedScope');
          expect(
            (await native.host.command({'op': 'snapshot'}))['rootCount'],
            0,
          );
        } finally {
          if (!rpc.isCompleted) rpc.complete(reply);
          await native.dispose();
        }
      },
    );
  }
  test(
    'foreground terminal result applies after attempt already returned Pending without replay RPC',
    () async {
      final native = await AuthProductHostFixture.createUnbound();
      final broker = OwnershipBroker();
      Map<String, Object?>? packet, reply;
      var calls = 0;
      final client = CampaignControlClient(
        (method, args) async {
          final actual = await native.host.invoke(method, args);
          if (method == 'finishOwnedScope') {
            calls++;
            packet = Map.of(args);
            reply = Map<String, Object?>.from(actual!);
            throw PlatformException(
              code: 'Unavailable',
              details: {
                'code': 'Unavailable',
                'accepted': null,
                'retryable': true,
              },
            );
          }
          return actual;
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
        final operation = beginOwnedControlDisposal(broker: broker),
            blocked = Completer<void>();
        operation.status.addListener(() {
          if (operation.status.value.stage ==
                  OwnedControlDisposalStage.blocked &&
              !blocked.isCompleted) {
            blocked.complete();
          }
        });
        await blocked.future.timeout(const Duration(seconds: 10));
        expect(calls, 1);
        final event = _event(
          broker.nativeCompletionBinding!,
          7,
          packet: packet,
          reply: reply,
          kind: 'foreground',
        );
        expect((await _offer(event))['disposition'], 'Received');
        expect(
          (await operation.done.timeout(const Duration(seconds: 5))).complete,
          true,
        );
        expect((await _offer(event))['disposition'], 'ResultReceived');
        expect(
          calls,
          1,
          reason:
              'committed result delivery cannot invoke a fresh/cached finish RPC',
        );
        matched('finishOwnedScope');
      } finally {
        await native.dispose();
      }
    },
  );

  for (final held in [true, false]) {
    test(
      'worker terminal handoff survives held=$held or exhausted RPC loss without new packet',
      () async {
        final native = await AuthProductHostFixture.createUnbound();
        final broker = OwnershipBroker();
        final committed = Completer<void>(),
            rpc = Completer<Map<String, Object?>>();
        Map<String, Object?>? packet, reply;
        var calls = 0;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(_work, (call) async {
              final result = await native.host.command({
                'op': 'worker.${call.method}',
                if (call.arguments != null) 'args': call.arguments,
              });
              if (call.method == 'finish') {
                calls++;
                packet = (call.arguments as Map).cast<String, Object?>();
                reply = result;
                if (!committed.isCompleted) committed.complete();
                if (held) return rpc.future;
                throw PlatformException(
                  code: 'Unavailable',
                ); // actual reply lost after commit/cached replay
              }
              return result;
            });
        try {
          await native.host.command({
            'op': 'new_session',
            'kind': 'worker',
            'task': 'community-upload-wake-v3',
          });
          broker.observeWorkerReady(await readWorkerReady(_work));
          final session = broker.bindWorkerSession(WorkerMode.legacy)!;
          final sending = sendWorkerFinish(
            _work,
            session,
            const OwnedDispatchOutcome('deferred'),
            broker: broker,
          );
          await committed.future.timeout(const Duration(seconds: 10));
          if (!held) expect(await sending, OwnedWorkerFinishState.pending);
          final event = _event(
            broker.nativeCompletionBinding!,
            4,
            packet: packet,
            reply: reply,
            kind: 'worker',
          );
          expect(
            (await _offer({
              ...event,
              'engineId': controlV2NewNonce(),
            }))['disposition'],
            'Ignored',
          );
          await expectLater(
            _offer({
              ...event,
              'terminalResult': {
                ...(event['terminalResult'] as Map),
                'packetDigest': 'f' * 64,
              },
            }),
            throwsA(isA<PlatformException>()),
          );
          expect((await _offer(event))['disposition'], 'Received');
          expect(rpc.isCompleted, false);
          if (held) {
            expect(
              await sending.timeout(const Duration(seconds: 5)),
              OwnedWorkerFinishState.sent,
            );
          } else {
            await Future<void>(() {});
          }

          expect(session.finishSent, true);
          expect((await _offer(event))['disposition'], 'ResultReceived');
          if (held) rpc.completeError(PlatformException(code: 'Unavailable'));
          await Future<void>(() {});
          expect(session.finishSent, true);
          expect(calls, held ? 1 : 3);
          matched('finish');
          final state = await native.host.command({'op': 'snapshot'});
          expect(state['scopeClosed'], true);
          expect(state['initialized'], false);
        } finally {
          if (!rpc.isCompleted) rpc.complete(reply!);
          await native.dispose();
        }
      },
    );
  }
  test(
    'ordinary progress received while busy survives idle and duplicate revision issues no finish',
    () async {
      final native = await AuthProductHostFixture.createUnbound();
      final broker = OwnershipBroker();
      final first = Completer<void>(),
          release = Completer<void>(),
          finished = Completer<void>();
      var calls = 0;
      final packets = <String>{};
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_work, (call) async {
            if (call.method == 'finish') {
              calls++;
              packets.add(controlV2Canonical(call.arguments));
              if (calls == 1) {
                first.complete();
                await release.future;
              }
              if (calls <= 3) {
                throw PlatformException(
                  code: 'Fault',
                ); // delivery failure, no fake native verdict
              }
            }
            final reply = await native.host.command({
              'op': 'worker.${call.method}',
              if (call.arguments != null) 'args': call.arguments,
            });
            if (call.method == 'finish' && !finished.isCompleted) {
              finished.complete();
            }
            return reply;
          });
      try {
        await native.host.command({
          'op': 'new_session',
          'kind': 'worker',
          'task': 'community-upload-wake-v3',
        });
        broker.observeWorkerReady(await readWorkerReady(_work));
        final session = broker.bindWorkerSession(WorkerMode.legacy)!;
        final sending = sendWorkerFinish(
          _work,
          session,
          const OwnedDispatchOutcome('deferred'),
          broker: broker,
        );
        await first.future;
        final event = _event(broker.nativeCompletionBinding!, 1);
        expect((await _offer(event))['disposition'], 'Received');
        expect(
          (await _offer(
            _event(broker.nativeCompletionBinding!, 2),
          ))['disposition'],
          'Received',
        );
        expect((await _offer(event))['disposition'], 'Received');
        expect(calls, 1);
        release.complete();
        expect(await sending, OwnedWorkerFinishState.pending);
        await finished.future.timeout(const Duration(seconds: 10));
        await Future<void>(() {});
        expect(session.finishSent, true);
        expect(calls, 4);
        expect(packets, hasLength(1));
        expect((await _offer(event))['disposition'], 'Closed');
        await Future<void>(() {});
        expect(calls, 4);
      } finally {
        if (!release.isCompleted) release.complete();
        await native.dispose();
      }
    },
  );
}
