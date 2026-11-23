// Protocol fault/race double only. The production stopAdmission/session/SQLite
// integration must run against the Kotlin host when its 4.4 implementation lands.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import '../../../support/control_v2_test_native.dart';

final class _ClosingNative {
  final native = ControlV2TestNative();
  bool closing = true, dropCancel = false, dropAck = false, wrongTicket = false;
  int cancels = 0, acks = 0;
  bool acked = false, rejectAck = false;
  final Map<String, Object?> cache = {};
  Future<Map<Object?, Object?>?> invoke(
    String method,
    Map<String, Object?> args,
  ) async {
    if (method == 'stageRequest' && closing) {
      native.calls.add(method);
      return {'code': 'CompletionPending', 'accepted': null, 'retryable': true};
    }
    if (method == 'cancelUnaccepted' && args.containsKey('ticket')) {
      native.contract.validate('args_cancelUnaccepted', args);
      native.calls.add('ticket:${args['unassignedPhase']}');
      final ticket = Map<String, Object?>.from(args['ticket'] as Map);
      final lane = ticket['lane'] as String;
      if (native.heads.containsKey(lane)) {
        return {
          'code': 'InvalidTransition',
          'accepted': false,
          'retryable': false,
        };
      }
      final phase = args['unassignedPhase'];
      if (phase == 'cancel') {
        if (cache.isEmpty) {
          cache.addAll(ticket);
          cancels++;
        }
      } else {
        if (cache.isEmpty) {
          return {
            'code': 'InvalidTransition',
            'accepted': false,
            'retryable': false,
          };
        }
        if (rejectAck) {
          rejectAck = false;
          return {
            'code': 'InvalidTransition',
            'accepted': false,
            'retryable': false,
          };
        }
        if (!acked) {
          acks++;
          acked = true;
        }
      }
      final reply = {
        'disposition': phase == 'cancel' ? 'Cancelled' : 'Acked',
        'grant': false,
        'accepted': true,
        'ticket': wrongTicket ? {...ticket, 'intentNonce': v2Db} : ticket,
        'intentState': 'retired',
      };
      if ((phase == 'cancel' && dropCancel) || (phase == 'ack' && dropAck)) {
        if (phase == 'cancel') {
          dropCancel = false;
        } else {
          dropAck = false;
        }
        throw StateError('phase_delivery_lost');
      }
      return reply;
    }
    return native.invoke(method, args);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'live closing cancels original ticket without restaging or business ACK',
    () async {
      final n = _ClosingNative();
      final transport = ControlV2Transport(n.invoke, newNonce: n.native.nonce);
      var local = 0;
      final intent = transport.intent(
        method: 'heartbeat',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.metadataRegistered,
        onCancelled: (_) {
          local++;
          expect(n.acks, 0);
        },
      );
      await expectLater(
        transport.executeOwned(intent),
        throwsA(
          isA<ControlV2NativeError>().having(
            (e) => e.code,
            'original closing reason',
            'CompletionPending',
          ),
        ),
      );
      expect(
        (intent.cancelled, transport.pendingCount, local, n.cancels, n.acks),
        (true, 0, 1, 1, 1),
      );
      expect(intent.sequence, isNull);
      expect(n.native.accepted['work'], 0);
      expect(n.native.calls.where((m) => m == 'stageRequest'), hasLength(1));
      expect(n.native.calls, isNot(contains('consumeRequest')));
      expect(n.native.calls, isNot(contains('ackRequest')));
    },
  );

  for (final phase in ['cancel', 'ack']) {
    test(
      'lost unassigned $phase reply retains same ticket and original consumer until ACK',
      () async {
        final n = _ClosingNative()
          ..dropCancel = phase == 'cancel'
          ..dropAck = phase == 'ack';
        final transport = ControlV2Transport(
          n.invoke,
          newNonce: n.native.nonce,
        );
        var local = 0;
        final intent = transport.intent(
          method: 'heartbeat',
          payload: {'handle': v2Participant},
          consumerOwner: v2Consumer,
          consume: (_, _) => ControlConsumption.metadataRegistered,
          onCancelled: (_) => local++,
        );
        await expectLater(transport.executeOwned(intent), throwsStateError);
        final nonce = intent.nonce;
        expect(intent.retired, false);
        expect(transport.pendingCount, 1);
        transport.sealAdmission();
        await transport.retryPendingRequests();
        expect(
          (intent.nonce, intent.sequence, intent.cancelled),
          (nonce, null, true),
        );
        expect(
          (local, n.cancels, n.acks, transport.pendingCount),
          (1, 1, 1, 0),
        );
        expect(n.native.heartbeats, 0);
        expect(n.native.calls.where((m) => m == 'stageRequest'), hasLength(1));
      },
    );
  }

  test(
    'stage winner keeps original handle and follows assigned cancellation',
    () async {
      final n = _ClosingNative()..closing = false;
      n.native.dropReply = 'stageRequest';
      final transport = ControlV2Transport(n.invoke, newNonce: n.native.nonce);
      var local = 0;
      final intent = transport.intent(
        method: 'heartbeat',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.metadataRegistered,
        onCancelled: (_) => local++,
      );
      await expectLater(transport.executeOwned(intent), throwsStateError);
      n.closing = true;
      await transport.cancelUnaccepted(intent);
      expect(intent.sequence, 1);
      expect(intent.cancelled, true);
      expect((local, n.cancels, n.native.heartbeats), (1, 0, 0));
      expect(n.native.calls, contains('ticket:cancel'));
      expect(n.native.calls, contains('consumeRequest'));
      expect(n.native.calls, contains('ackRequest'));
      expect(n.native.calls.where((m) => m == 'stageRequest'), hasLength(1));
    },
  );

  test(
    'unassigned reply mismatch never registers local completion or ACK',
    () async {
      final n = _ClosingNative()..wrongTicket = true;
      final transport = ControlV2Transport(n.invoke, newNonce: n.native.nonce);
      var local = 0;
      final intent = transport.intent(
        method: 'heartbeat',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.metadataRegistered,
        onCancelled: (_) => local++,
      );
      await expectLater(
        transport.executeOwned(intent),
        throwsA(isA<ControlV2ProtocolError>()),
      );
      expect((local, n.acks, transport.pendingCount), (0, 0, 1));
      n.wrongTicket = false;
      await transport.retryPendingRequests();
      expect((local, n.acks, transport.pendingCount), (1, 1, 0));
    },
  );
  test(
    'ACK rejection cannot masquerade as a stage winner or erase its pin',
    () async {
      final n = _ClosingNative()..rejectAck = true;
      final transport = ControlV2Transport(n.invoke, newNonce: n.native.nonce);
      var local = 0;
      final intent = transport.intent(
        method: 'heartbeat',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.metadataRegistered,
        onCancelled: (_) => local++,
      );
      await expectLater(
        transport.executeOwned(intent),
        throwsA(isA<ControlV2NativeError>()),
      );
      expect((local, n.cancels, n.acks, intent.retired), (1, 1, 0, false));
      expect(n.native.calls, isNot(contains('resolveRequest')));
      await transport.retryPendingRequests();
      expect((local, n.cancels, n.acks, intent.cancelled), (1, 1, 1, true));
    },
  );

  test(
    'local never-issued intent can be suppressed without touching another lane head',
    () async {
      final n = _ClosingNative();
      final transport = ControlV2Transport(n.invoke, newNonce: n.native.nonce);
      var local = 0;
      final intent = transport.intent(
        method: 'heartbeat',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.metadataRegistered,
        onCancelled: (_) => local++,
      );
      await transport.cancelUnaccepted(intent);
      expect((local, intent.cancelled, transport.pendingCount), (1, true, 0));
      expect(n.native.calls, isEmpty);
    },
  );
  test(
    'execute winner is consumed as original replay, never discarded or regranted',
    () async {
      final n = _ClosingNative()..closing = false;
      n.native.dropReply = 'stageRequest';
      final transport = ControlV2Transport(n.invoke, newNonce: n.native.nonce);
      var local = 0, results = 0;
      final intent = transport.intent(
        method: 'heartbeat',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, result) {
          results++;
          expect(result.replayed, true);
          expect(result.grant, false);
          return ControlConsumption.metadataRegistered;
        },
        onCancelled: (_) => local++,
      );
      await expectLater(transport.executeOwned(intent), throwsStateError);
      await n.native.invoke('executeRequest', {
        'handle': n.native.heads['work']!,
      });
      n.closing = true;
      final result = await transport.cancelUnaccepted(intent);
      expect((result!.replayed, result.grant), (true, false));
      expect(
        (local, results, n.native.heartbeats, transport.pendingCount),
        (0, 1, 1, 0),
      );
      expect(intent.cancelled, false);
      expect(intent.retired, true);
    },
  );
}
