// ENGINE-ORPHAN 4.1 / D240 Dart transport wire. The invoker below records and
// answers one RPC; it is not a native waiter and these are not native results.
// Actual native waiter delivery runs on the Android channel host (Kotlin lane).
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/community/campaign/control/control_v2_codec.dart';
import 'package:safetyreport/community/campaign/control/control_v2_transport.dart';

const _waiter = '7d3c1f62-5a0b-4f7e-9c11-2b8e4a6d0f01';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<(String, Map<String, Object?>)> calls;
  late Future<Map<Object?, Object?>?> Function(String, Map<String, Object?>)
  answer;
  late ControlV2Transport transport;
  setUp(() {
    calls = [];
    transport = ControlV2Transport((method, args) {
      calls.add((method, args));
      return answer(method, args);
    }, newNonce: () => throw StateError('no nonce for a wake'));
  });
  Map<String, Object?> available(String waiterId, int generation) => {
    'disposition': 'BootstrapAvailable',
    'grant': false,
    'waiterId': waiterId,
    'generation': generation,
  };

  test(
    'one attempt sends only protocol/waiterId/generation and returns a wake',
    () async {
      answer = (_, args) async =>
          available(args['waiterId'] as String, args['generation'] as int);
      final wake = await transport.awaitBootstrapAvailability(
        waiterId: _waiter,
        generation: 3,
      );
      expect((wake.waiterId, wake.generation), (_waiter, 3));
      expect(calls, hasLength(1), reason: 'no status/get before or after');
      expect(calls.single.$1, 'awaitBootstrapAvailability');
      expect(calls.single.$2, {
        'protocol': 2,
        'waiterId': _waiter,
        'generation': 3,
      });
      expect(wake.toString(), isNot(contains(_waiter)));
    },
  );

  for (final (name, reply) in [
    ('other waiterId', available('00000000-0000-4000-8000-000000000001', 3)),
    ('other generation', available(_waiter, 2)),
  ]) {
    test('reply naming $name is a protocol fault, not a wake', () async {
      answer = (_, _) async => reply;
      await expectLater(
        transport.awaitBootstrapAvailability(waiterId: _waiter, generation: 3),
        throwsA(
          isA<ControlV2ProtocolError>().having(
            (e) => e.rule,
            'rule',
            'bootstrap_waiter_binding',
          ),
        ),
      );
    });
  }

  for (final (name, reply) in [
    ('grant true', {...available(_waiter, 1), 'grant': true}),
    ('capability', {...available(_waiter, 1), 'capability': 'x'}),
    ('other disposition', {...available(_waiter, 1), 'disposition': 'Ready'}),
    ('no generation', {...available(_waiter, 1)}..remove('generation')),
  ]) {
    test('reply with $name fails the contract shape', () async {
      answer = (_, _) async => reply;
      await expectLater(
        transport.awaitBootstrapAvailability(waiterId: _waiter, generation: 1),
        throwsA(isA<ControlV2ProtocolError>()),
      );
    });
  }

  for (final code in ['Busy', 'Retired', 'CompletionUnavailable', 'Invalid']) {
    test('native $code reaches the gateway as that native code', () async {
      answer = (_, _) async => throw PlatformException(
        code: code,
        details: {
          'code': code,
          'accepted': code.startsWith('Completion') ? null : false,
          'retryable': false,
        },
      );
      await expectLater(
        transport.awaitBootstrapAvailability(waiterId: _waiter, generation: 1),
        throwsA(
          isA<ControlV2NativeError>().having((e) => e.code, 'code', code),
        ),
      );
      expect(calls, hasLength(1), reason: 'transport never re-sends');
    });
  }

  test(
    'a pending deferred reply is not owner work and is never retried or timed out',
    () async {
      final pending = Completer<Map<Object?, Object?>?>();
      answer = (_, _) => pending.future;
      var settled = false;
      final wait = transport
          .awaitBootstrapAvailability(waiterId: _waiter, generation: 1)
          .whenComplete(() => settled = true);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(transport.activeCallCount, 0);
      expect(transport.activeOwnerWorkCount, 0);
      await transport.waitForCalls().timeout(const Duration(seconds: 1));
      expect(settled, false);
      expect(calls, hasLength(1));
      pending.complete(available(_waiter, 1));
      expect((await wait).generation, 1);
    },
  );

  test('a closed source cannot register a waiter', () async {
    answer = (_, _) async => throw StateError('must not be sent');
    transport.sealAdmission();
    await expectLater(
      transport.awaitBootstrapAvailability(waiterId: _waiter, generation: 1),
      throwsA(isA<ControlV2Wait>()),
    );
    expect(calls, isEmpty);
  });

  test('argument shape is checked before sending', () async {
    answer = (_, _) async => throw StateError('must not be sent');
    await expectLater(
      transport.awaitBootstrapAvailability(
        waiterId: 'not-a-uuid',
        generation: 1,
      ),
      throwsA(isA<ControlV2ProtocolError>()),
    );
    await expectLater(
      transport.awaitBootstrapAvailability(waiterId: _waiter, generation: 0),
      throwsA(isA<ControlV2ProtocolError>()),
    );
    expect(calls, isEmpty);
  });

  group('D240 purpose', () {
    test('only the three bootstrap stages can be labelled', () {
      answer = (_, _) async => throw StateError('must not be sent');
      expect(ControlV2Contract.instance.bootstrapPurposeMethods, {
        'beginBootstrap',
        'bootstrapDbVerified',
        'bootstrapActualEnd',
      });
      for (final method in ['heartbeat', 'releaseStop', 'dbResetObserved']) {
        expect(
          () => transport.bootstrapIntent(
            method: method,
            payload: const {},
            consumerOwner: _waiter,
            consume: (_, _) => ControlConsumption.metadataRegistered,
          ),
          throwsArgumentError,
        );
      }
      expect(calls, isEmpty);
    });

    test('signed core carries purpose only when present', () {
      final contract = ControlV2Contract.instance;
      final ticket = <String, Object?>{
        'protocol': 2,
        'ledgerEpoch': _waiter,
        'processEpoch': _waiter,
        'rootId': _waiter,
        'lane': 'work',
        'producer': 'dartRoot',
        'intentOrdinal': 1,
        'intentNonce': _waiter,
        'consumerOwner': _waiter,
      };
      expect(contract.ticketCore(ticket).containsKey('purpose'), false);
      final unlabelled = controlV2Canonical(contract.ticketCore(ticket));
      final labelled = controlV2Canonical(
        contract.ticketCore({...ticket, 'purpose': 'bootstrap'}),
      );
      expect(labelled, isNot(unlabelled));
      expect(
        controlV2Canonical(
          contract.ticketCore({...ticket, 'purpose': 'bootstrap'})
            ..remove('purpose'),
        ),
        unlabelled,
        reason: 'old canonical bytes are unchanged for an unlabelled ticket',
      );
    });
  });
}
