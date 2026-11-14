// Protocol fault probes only; native business correctness is exercised by the
// actual Kotlin host regressions in dart_*_lane_*_test.dart.
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/ownership.dart';
import '../../../support/control_v2_test_native.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'retryable rollback and ambiguous rejection preserve original intent',
    () async {
      for (final accepted in <bool?>[false, null]) {
        final native = ControlV2TestNative();
        var fail = true, cancelled = 0;
        final transport = ControlV2Transport((method, args) async {
          if (method == 'executeRequest' && fail) {
            fail = false;
            return {
              'code': accepted == false ? 'StorageWait' : 'Fault',
              'accepted': accepted,
              'retryable': accepted == false,
            };
          }
          return native.invoke(method, args);
        }, newNonce: native.nonce);
        final intent = transport.intent(
          method: 'heartbeat',
          payload: {'handle': v2Participant},
          consumerOwner: v2Consumer,
          consume: (_, _) => ControlConsumption.metadataRegistered,
          onCancelled: (_) => cancelled++,
        );
        await expectLater(
          transport.executeOwned(intent),
          throwsA(isA<ControlV2NativeError>()),
        );
        final id = intent.requestId, nonce = intent.nonce;
        expect(intent.retired, false);
        await transport.retryPendingRequests();
        expect((intent.requestId, intent.nonce), (id, nonce));
        expect(intent.retired, true);
        expect(native.heartbeats, 1);
        expect(cancelled, 0);
        expect(native.calls, isNot(contains('cancelUnaccepted')));
      }
    },
  );

  test(
    'a failed work sweep still consumes and ACKs the original settle head',
    () async {
      final native = ControlV2TestNative();
      var blockWork = true, dropSettle = true;
      final transport = ControlV2Transport((method, args) async {
        final handle = args['handle'];
        if (method == 'executeRequest' && handle is Map) {
          if (handle['lane'] == 'work' && blockWork) {
            return {
              'code': 'StorageWait',
              'accepted': false,
              'retryable': true,
            };
          }
          if (handle['lane'] == 'settle' && dropSettle) {
            dropSettle = false;
            await native.invoke(method, args);
            throw StateError('lost_settle_reply');
          }
        }
        return native.invoke(method, args);
      }, newNonce: native.nonce);
      final work = transport.intent(
        method: 'heartbeat',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.metadataRegistered,
      );
      final settle = transport.intent(
        method: 'bootstrapActualEnd',
        payload: {'capability': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.cleanupConfirmed,
      );
      await expectLater(
        transport.execute(work),
        throwsA(isA<ControlV2NativeError>()),
      );
      await expectLater(transport.execute(settle), throwsStateError);
      await expectLater(
        transport.retryPendingRequests(),
        throwsA(isA<ControlV2NativeError>()),
      );
      expect(work.retired, false);
      expect(settle.retired, true);
      expect(transport.pendingCount, 1);
      blockWork = false;
      await transport.retryPendingRequests();
      expect(transport.pendingCount, 0);
    },
  );

  test(
    'broker still retries resource cleanup after a work transport failure',
    () async {
      final native = ControlV2TestNative();
      final broker = OwnershipBroker();
      final transport = broker.controlTransport(
        invoke: (method, args) async {
          if (method == 'executeRequest') {
            return {
              'code': 'StorageWait',
              'accepted': false,
              'retryable': true,
            };
          }
          return native.invoke(method, args);
        },
        newNonce: native.nonce,
      );
      final request = transport.intent(
        method: 'heartbeat',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, _) => ControlConsumption.observed,
      );
      await expectLater(
        transport.execute(request),
        throwsA(isA<ControlV2NativeError>()),
      );
      final op = broker.beginBootstrapScope()!;
      var cleanups = 0;
      op.cleanup = () async {
        cleanups++;
        return false;
      };
      broker.markCleanupPending(op, 'original_resource_duty');
      await expectLater(
        broker.retryPendingCleanups(),
        throwsA(isA<ControlV2NativeError>()),
      );
      expect(cleanups, 1);
      expect(broker.bootstrapCleanupPending, true);
      expect(request.retired, false);
    },
  );

  test(
    'GC of source op cannot authorize a fresh grant returned during cancel',
    () async {
      final native = ControlV2TestNative();
      final broker = OwnershipBroker();
      var forge = true, reductions = 0, cancellations = 0;
      final transport = broker.controlTransport(
        invoke: (method, args) async {
          final raw = await native.invoke(method, args);
          if (method == 'resolveRequest' &&
              forge &&
              raw?['disposition'] == 'AcceptedMine') {
            final reply = Map<String, Object?>.from(raw!['reply'] as Map);
            final result = Map<String, Object?>.from(reply['result'] as Map);
            return {
              ...raw,
              'reply': {
                ...reply,
                'result': {...result, 'grant': true, 'replayed': false},
              },
            };
          }
          return raw;
        },
        newNonce: native.nonce,
      );
      final op = broker.beginBootstrapScope()!;
      native.dropReply = 'executeRequest';
      final intent = transport.intent(
        method: 'enterUnit',
        payload: {'handle': v2Participant},
        consumerOwner: v2Consumer,
        consume: (_, result) {
          reductions++;
          expect(result.grant, false);
          expect(result.replayed, true);
          return ControlConsumption.replaySuppressed;
        },
        onCancelled: (_) => cancellations++,
      );
      await expectLater(transport.execute(intent), throwsStateError);
      final id = intent.requestId;
      broker.endBootstrapScope(op);
      expect(op.closed, true);
      await expectLater(
        transport.cancelUnaccepted(intent),
        throwsA(
          isA<ControlV2ProtocolError>().having(
            (e) => e.rule,
            'rule',
            'cancel_replay_grant',
          ),
        ),
      );
      expect((reductions, cancellations, transport.pendingCount), (0, 0, 1));
      expect(native.calls, isNot(contains('consumeRequest')));
      forge = false;
      await transport.cancelUnaccepted(intent);
      expect((reductions, cancellations, transport.pendingCount), (1, 0, 0));
      expect(intent.requestId, id);
      expect(native.bodies, 1);
    },
  );
}
