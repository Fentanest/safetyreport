import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/control_channel.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';

import '../../../support/control_v2_test_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ControlV2TestNative native;
  late ControlV2Transport transport;
  setUp(() {
    native = ControlV2TestNative();
    transport = ControlV2Transport(native.invoke, newNonce: native.nonce);
  });

  ControlRequestIntent metadata({ControlV2Reducer? consume}) =>
      transport.intent(
        method: 'heartbeat',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: consume ?? (_, _) => ControlConsumption.metadataRegistered,
      );

  test('one engine broker shares two lane transport across clients', () {
    final broker = OwnershipBroker();
    final first = broker.controlTransport(
      invoke: native.invoke,
      newNonce: native.nonce,
    );
    expect(identical(first, broker.controlTransport()), isTrue);
  });

  test(
    'client v2 port shares engine authority and never calls legacy mutation channel',
    () async {
      final broker = OwnershipBroker();
      Future<Map<Object?, Object?>?> legacy(
        String method,
        Map<String, Object?> args,
      ) => throw StateError('legacy_mutation_forbidden');
      final first = CampaignControlClient(
        legacy,
        newRequestId: native.nonce,
        broker: broker,
        v2Invoke: native.invoke,
      );
      final second = CampaignControlClient(
        legacy,
        newRequestId: native.nonce,
        broker: broker,
        v2Invoke: native.invoke,
      );
      final request = first.request(
        method: 'heartbeat',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.metadataRegistered,
      );
      expect(identical(first.transport, second.transport), isTrue);
      await second.executeRequest(request);
      expect(request.sequence, 1);
      expect(native.heartbeats, 1);
    },
  );

  test(
    'root attachment -> issue -> snapshot -> stage -> execute -> reduce -> consume -> ACK',
    () async {
      final intent = metadata(
        consume: (_, result) {
          expect(native.calls.last, 'executeRequest');
          expect(native.receipts, hasLength(1));
          expect(result.code, 'Running');
          native.calls.add('local_consumer_registered');
          return ControlConsumption.metadataRegistered;
        },
      );
      await transport.execute(intent);
      expect(native.calls, [
        'status',
        'issueIntentTicket',
        'laneSnapshot',
        'stageRequest',
        'executeRequest',
        'local_consumer_registered',
        'consumeRequest',
        'ackRequest',
      ]);
      expect(intent.sequence, 1);
      expect(intent.retired, isTrue);
      expect(transport.pendingCount, 0);
      expect(native.receipts, isEmpty);
      expect(native.heartbeats, 1);
    },
  );

  test(
    'real StandardMethodCodec/MethodChannel with schema-shaped native double',
    () async {
      const channel = MethodChannel(campaignControlV2ChannelName);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => native.invoke(
          call.method,
          Map<String, Object?>.from(call.arguments as Map),
        ),
      );
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      transport = ControlV2Transport(
        controlV2MethodChannelInvoker(channel),
        newNonce: native.nonce,
      );
      await transport.execute(metadata());
      expect(native.accepted['work'], 1);
      expect(native.receipts, isEmpty);
    },
  );

  for (final dropped in [
    'issueIntentTicket',
    'stageRequest',
    'executeRequest',
    'consumeRequest',
    'ackRequest',
  ]) {
    test('$dropped reply lost keeps exact intent and applies once', () async {
      native.dropReply = dropped;
      var reductions = 0;
      final intent = metadata(
        consume: (_, _) {
          reductions++;
          return ControlConsumption.metadataRegistered;
        },
      );
      await expectLater(transport.execute(intent), throwsStateError);
      final assigned = intent.requestId;
      expect(transport.pendingCount, 1);
      final result = await transport.execute(intent);
      expect(result.grant, isFalse);
      expect(intent.sequence, 1);
      if (assigned != null) expect(intent.requestId, assigned);
      expect(native.heartbeats, 1);
      expect(reductions, 1);
      expect(native.receipts, isEmpty);
      expect(transport.pendingCount, 0);
      expect(native.calls.where((m) => m == 'stageRequest'), hasLength(1));
      if (dropped == 'ackRequest') {
        expect(native.calls.where((m) => m == 'executeRequest'), hasLength(1));
      }
    });
  }

  test(
    'native seq1 completed before Dart ordinal1 uses authoritative seq2',
    () async {
      native.accepted['work'] = 1;
      final intent = metadata();
      await transport.execute(intent);
      expect(intent.sequence, 2);
      expect(native.accepted['work'], 2);
      expect(native.ordinals['work'], 2);
    },
  );

  test(
    'snapshot-stage race re-observes only after native unassigned proof',
    () async {
      native.competeAtStage = true;
      final intent = metadata();
      await expectLater(
        transport.execute(intent),
        throwsA(isA<ControlV2Wait>()),
      );
      expect(intent.sequence, isNull);
      final ticket = native.issued['work'];
      await transport.execute(intent);
      expect(intent.sequence, 2);
      expect(ticket!['intentNonce'], intent.nonce);
      expect(ticket['intentOrdinal'], 1);
      expect(native.calls.where((m) => m == 'issueIntentTicket'), hasLength(1));
      expect(native.calls.where((m) => m == 'laneSnapshot'), hasLength(2));
      expect(native.heartbeats, 1);
    },
  );

  test(
    'confirmed rollback retries the same staged handle without cursor skip',
    () async {
      native.rollbackMethod = 'executeRequest';
      final intent = metadata();
      await expectLater(
        transport.execute(intent),
        throwsA(
          isA<ControlV2NativeError>().having(
            (e) => e.accepted,
            'accepted',
            false,
          ),
        ),
      );
      expect(native.accepted['work'], 0);
      final id = intent.requestId;
      await transport.execute(intent);
      expect(intent.requestId, id);
      expect(native.accepted['work'], 1);
      expect(native.calls.where((m) => m == 'stageRequest'), hasLength(1));
    },
  );

  test('lost enter grant replays with no new business start', () async {
    native.dropReply = 'executeRequest';
    var actualBodies = 0;
    final intent = transport.intent(
      method: 'enterUnit',
      payload: {'handle': v2Participant},
      consumerOwner: v2Consumer,
      consume: (_, result) {
        if (result.grant) actualBodies++;
        return result.grant
            ? ControlConsumption.freshEnterOwned
            : ControlConsumption.replaySuppressed;
      },
    );
    await expectLater(transport.execute(intent), throwsStateError);
    final result = await transport.execute(intent);
    expect(result.grant, isFalse);
    expect(result.replayed, isTrue);
    expect(actualBodies, 0);
    expect(
      native.bodies,
      1,
    ); // native admission count, distinct from product body
  });

  test(
    'consumer throw leaves receipt pinned and resumes with native replay',
    () async {
      var calls = 0;
      final grants = <bool>[];
      final intent = transport.intent(
        method: 'enterUnit',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, result) {
          grants.add(result.grant);
          if (calls++ == 0) throw StateError('consumer_registration_failed');
          return ControlConsumption.replaySuppressed;
        },
      );
      await expectLater(transport.execute(intent), throwsStateError);
      expect(native.calls, isNot(contains('consumeRequest')));
      expect(native.calls, isNot(contains('ackRequest')));
      expect(native.receipts, hasLength(1));
      await transport.execute(intent);
      expect(grants, [true, false]);
      expect(native.bodies, 1);
    },
  );

  test(
    'retired object and concurrent same intent never receive a second grant',
    () async {
      var reductions = 0;
      final intent = transport.intent(
        method: 'enterUnit',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, _) {
          reductions++;
          return ControlConsumption.freshEnterOwned;
        },
      );
      final results = await Future.wait([
        transport.execute(intent),
        transport.execute(intent),
      ]);
      expect(results.map((r) => r.grant), [true, false]);
      final calls = native.calls.length;
      final replay = await transport.execute(intent);
      expect(replay.grant, isFalse);
      expect(native.calls.length, calls);
      expect(reductions, 1);
    },
  );

  test('same payload different nonce stays a separate intent', () async {
    final first = metadata(), second = metadata();
    expect(first.nonce, isNot(second.nonce));
    await Future.wait([transport.execute(first), transport.execute(second)]);
    expect(first.sequence, 1);
    expect(second.sequence, 2);
    expect(native.heartbeats, 2);
  });

  test(
    'cancel staged transport registers original semantic duty before ACK',
    () async {
      native.rollbackMethod = 'executeRequest';
      var semanticDuty = false;
      final intent = transport.intent(
        method: 'heartbeat',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.metadataRegistered,
        onCancelled: (_) {
          expect(native.calls.last, 'cancelUnaccepted');
          semanticDuty = true;
        },
      );
      await expectLater(
        transport.execute(intent),
        throwsA(isA<ControlV2NativeError>()),
      );
      final id = intent.requestId;
      expect(await transport.cancelUnaccepted(intent), isNull);
      expect(intent.requestId, id);
      expect(semanticDuty, isTrue);
      expect(intent.retired, isTrue);
      expect(native.heartbeats, 0);
      expect(native.accepted['work'], 1);
      expect(transport.pendingCount, 0);
      await expectLater(
        transport.execute(intent),
        throwsA(isA<ControlV2Wait>()),
      );
    },
  );

  test(
    'cancel reply loss resolves same cancelled handle and does not execute',
    () async {
      native.rollbackMethod = 'executeRequest';
      var cancellations = 0;
      final intent = transport.intent(
        method: 'heartbeat',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.metadataRegistered,
        onCancelled: (_) => cancellations++,
      );
      await expectLater(
        transport.execute(intent),
        throwsA(isA<ControlV2NativeError>()),
      );
      native.dropReply = 'cancelUnaccepted';
      await expectLater(transport.cancelUnaccepted(intent), throwsStateError);
      await transport.cancelUnaccepted(intent);
      expect(cancellations, 1);
      expect(native.heartbeats, 0);
      expect(native.calls.where((m) => m == 'cancelUnaccepted'), hasLength(1));
      expect(intent.retired, isTrue);
    },
  );

  test('cancel cannot discard committed outcome when execute won', () async {
    native.dropReply = 'executeRequest';
    var semanticDuty = false;
    var consumedResult = false;
    final intent = transport.intent(
      method: 'heartbeat',
      payload: {'handle': v2Participant},
      consumerOwner: v2Consumer,
      consume: (_, result) {
        expect(result.replayed, isTrue);
        consumedResult = true;
        return ControlConsumption.metadataRegistered;
      },
      onCancelled: (_) => semanticDuty = true,
    );
    await expectLater(transport.execute(intent), throwsStateError);
    await transport.cancelUnaccepted(intent);
    expect(semanticDuty, isFalse);
    expect(consumedResult, isTrue);
    expect(native.heartbeats, 1);
    expect(intent.retired, isTrue);
  });

  test(
    'unknown disposition cannot rewrite assigned request or clear pending head',
    () async {
      native.dropReply = 'executeRequest';
      final intent = metadata();
      await expectLater(transport.execute(intent), throwsStateError);
      final id = intent.requestId;
      native.resolveDisposition = 'UnknownDisposition';
      await expectLater(
        transport.execute(intent),
        throwsA(isA<ControlV2Wait>()),
      );
      expect(intent.requestId, id);
      expect(transport.pendingCount, 1);
      expect(native.calls.where((m) => m == 'stageRequest'), hasLength(1));
      expect(native.calls.where((m) => m == 'issueIntentTicket'), hasLength(1));
      expect(native.calls, isNot(contains('ackRequest')));
    },
  );

  test(
    'unknown work head blocks other work but independent settle still ACKs',
    () async {
      native.dropReply = 'executeRequest';
      final first = metadata();
      await expectLater(transport.execute(first), throwsStateError);
      await expectLater(
        transport.execute(metadata()),
        throwsA(isA<ControlV2Wait>()),
      );
      final settle = transport.intent(
        method: 'bootstrapActualEnd',
        payload: {'capability': v2Consumer},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.cleanupConfirmed,
      );
      await transport.execute(settle);
      expect(settle.sequence, 1);
      expect(transport.pendingCount, 1);
      expect(native.receipts.keys, ['work']);
      await transport.execute(first);
      expect(transport.pendingCount, 0);
    },
  );

  test('ACK rollback retains consumed receipt and retries only ACK', () async {
    native.ackRollback = true;
    final intent = metadata();
    await expectLater(
      transport.execute(intent),
      throwsA(
        isA<ControlV2NativeError>()
            .having((error) => error.code, 'code', 'StorageWait')
            .having((error) => error.accepted, 'accepted', false),
      ),
    );
    expect(intent.retired, isFalse);
    expect(transport.pendingCount, 1);
    native.ackRollback = false;
    await transport.execute(intent);
    expect(native.calls.where((m) => m == 'executeRequest'), hasLength(1));
    expect(native.calls.where((m) => m == 'consumeRequest'), hasLength(1));
    expect(native.calls.where((m) => m == 'ackRequest'), hasLength(2));
  });

  test('malformed result is never consumed or ACKed', () async {
    native.malformedResult = true;
    final intent = metadata();
    await expectLater(
      transport.execute(intent),
      throwsA(isA<ControlV2ProtocolError>()),
    );
    expect(native.calls, isNot(contains('consumeRequest')));
    expect(native.calls, isNot(contains('ackRequest')));
    expect(transport.pendingCount, 1);
    // The real stored receipt can subsequently resolve the uncertain delivery.
    await transport.execute(intent);
    expect(native.heartbeats, 1);
  });

  test('wrong handle digest or owner never executes or ACKs', () async {
    native.wrongHandle = true;
    final intent = metadata();
    await expectLater(
      transport.execute(intent),
      throwsA(isA<ControlV2ProtocolError>()),
    );
    expect(native.calls, isNot(contains('executeRequest')));
    expect(native.calls, isNot(contains('ackRequest')));
    expect(transport.pendingCount, 1);
  });

  test('different signed core is rejected before staging', () async {
    native.wrongTicket = true;
    await expectLater(
      transport.execute(metadata()),
      throwsA(isA<ControlV2ProtocolError>()),
    );
    expect(native.calls, isNot(contains('stageRequest')));
    expect(transport.pendingCount, 1);
  });

  test('another transport cannot adopt local intent', () async {
    final other = ControlV2Transport(native.invoke, newNonce: native.nonce);
    expect(
      () => other.execute(metadata()),
      throwsA(isA<ControlV2ProtocolError>()),
    );
    expect(native.calls, isEmpty);
  });

  test(
    'seal forbids new work and still permits original settle obligation',
    () async {
      // Closing preserves the already attached original scope; it cannot
      // attach a new root merely to construct a cleanup obligation.
      await transport.status();
      final settle = transport.intent(
        method: 'bootstrapActualEnd',
        payload: {'capability': v2Consumer},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.cleanupConfirmed,
      );
      transport.sealAdmission();
      expect(() => metadata(), throwsA(isA<ControlV2Wait>()));
      await transport.execute(settle);
      expect(settle.retired, isTrue);
    },
  );

  test(
    'historical intent count does not grow engine transport registry',
    () async {
      for (var i = 0; i < 250; i++) {
        await transport.execute(metadata());
        expect(transport.pendingCount, 0);
        expect(native.receipts, isEmpty);
        expect(native.issued, isEmpty);
      }
      expect(native.heartbeats, 250);
      // Fast double test only; real SQLite 20k/100k remains an integration gate.
    },
  );
}
