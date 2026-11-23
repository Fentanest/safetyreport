// Review P3-1: a helper scope-settle attempt that produces no evidence still releases NOTHING (fail-safe, same
// claim retries later), and its failure is recorded by a closed kind instead of vanishing in `catch (_) {}`.
import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_test/flutter_test.dart';
import 'package:safetyreport/services/orphan_db_recovery.dart';
// ignore: implementation_imports
import 'package:sqflite_common_ffi/src/method_call.dart' show FfiMethodCall;

class _Receipts implements ScopeReceiptSource {
  _Receipts(this.fail);
  final Object Function() fail;
  var calls = 0;
  @override
  Future<int> finishScopes(
    ReclaimClaim c,
    String o,
    String f,
    String h,
    List<int> s,
  ) async {
    calls++;
    throw fail();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late ReceivePort observer;
  setUp(() {
    OrphanDbRecovery.scopeSettleFailures.clear();
    // The helper's exit is on record: the settle reaches the native receipt step.
    observer = ReceivePort()
      ..listen((m) {
        if (m is List && m.first == 'record') {
          (m[2] as SendPort).send({'exited': true});
        }
      });
    IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
    IsolateNameServer.registerPortWithName(
      observer.sendPort,
      HelperExitObserver.portName,
    );
  });
  tearDown(() {
    IsolateNameServer.removePortNameMapping(HelperExitObserver.portName);
    observer.close();
  });

  for (final (name, fail, kind)
      in <(String, Object Function(), ScopeSettleFailure)>[
        (
          'native refusal',
          () => PlatformException(code: 'FILE_STORAGE'),
          ScopeSettleFailure.nativeRefused,
        ),
        ('timeout', () => TimeoutException('x'), ScopeSettleFailure.timeout),
        (
          'protocol',
          () => StateError('reply'),
          ScopeSettleFailure.helperProtocol,
        ),
        ('anything else', () => Exception('x'), ScopeSettleFailure.other),
      ]) {
    test('$name: nothing released, kind recorded', () async {
      final receipts = _Receipts(fail);
      final released = await OrphanDbRecovery.debugSettleScopes(
        receipts,
        const ReclaimClaim('claim', 'op'),
        'owner',
        '/data/community.db',
        [
          {'host': 'abcdef12', 'id': 7},
        ],
      );
      expect(
        receipts.calls,
        1,
        reason: 'the receipt step was actually attempted',
      );
      expect(released, 0);
      expect(OrphanDbRecovery.scopeSettleFailures, {kind: 1});
    });
  }

  // Review P3-3: busy only because of other family work → wait for the helper's idle event, then reclaim again.
  group('busy scope is re-settled when its family becomes idle', () {
    late ReceivePort helper;
    late Completer<void> idle;
    late List<Completer<void>> idleWaits;
    late List<String> methods;
    late ReclaimClaims savedClaims;
    late SendPort? Function(String) savedLookup;
    late List<String> acquired;
    setUp(() {
      IsolateNameServer.removePortNameMapping(
        HelperExitObserver.portName,
      ); // helper alive, no exit record
      idle = Completer<void>();
      idleWaits = [];
      methods = [];
      acquired = [];
      helper = ReceivePort()
        ..listen((m) async {
          final map = m as Map;
          final reply = map['sendPort'] as SendPort;
          final call = FfiMethodCall.fromDataMap(map)!;
          methods.add(call.method);
          switch (call.method) {
            case 'srHost':
              reply.send({
                'result': {'hostId': 'abcdef12'},
              });
            case 'srSettleScope':
              reply.send({
                'result': {
                  'hostId': 'abcdef12',
                  'status': {'7': 'busy'},
                },
              });
            case 'srWhenScopeFamilyIdle':
              // The first wait answers when [idle] completes; later waits each get their own event.
              final event = idleWaits.isEmpty ? idle : Completer<void>();
              idleWaits.add(event);
              await event.future;
              reply.send({
                'result': {'hostId': 'abcdef12', 'idle': 'idle'},
              });
            default:
              reply.send({'result': null}); // ping
          }
        });
      savedLookup = OrphanDbRecovery.lookupHelper;
      OrphanDbRecovery.lookupHelper = (_) => helper.sendPort;
      savedClaims = OrphanDbRecovery.claims;
      OrphanDbRecovery.claims = _CountingClaims(acquired);
    });
    tearDown(() {
      OrphanDbRecovery.rerunReclaim = OrphanDbRecovery.reclaim;
      for (final w in idleWaits) {
        if (!w.isCompleted) w.complete();
      }
      OrphanDbRecovery.lookupHelper = savedLookup;
      OrphanDbRecovery.claims = savedClaims;
      helper.close();
    });

    test(
      'nothing is released while busy; the idle event triggers exactly one more reclaim',
      () async {
        final released = await OrphanDbRecovery.debugSettleScopes(
          _Receipts(() => StateError('must not finish while busy')),
          const ReclaimClaim('claim', 'op'),
          'owner',
          '/data/community.db',
          [
            {'host': 'abcdef12', 'id': 7},
          ],
        );
        expect(released, 0);
        await pumpEventQueue();
        expect(
          methods.where((m) => m == 'srWhenScopeFamilyIdle'),
          hasLength(1),
        );
        expect(
          acquired,
          isEmpty,
          reason: 'no reclaim before the family is idle (no polling)',
        );
        idle.complete();
        await pumpEventQueue(times: 50);
        expect(acquired, [
          '/data/community.db',
        ], reason: 'the same family is reclaimed once more');
      },
    );

    test(
      'round-2 P3-B: a nested re-run keeps its own wait; no duplicate wait for the same owner/family',
      () async {
        Future<int> settle() => OrphanDbRecovery.debugSettleScopes(
          _Receipts(() => StateError('must not finish while busy')),
          const ReclaimClaim('claim', 'op'),
          'owner',
          '/data/community.db',
          [
            {'host': 'abcdef12', 'id': 7},
          ],
        );
        // The re-run itself settles again and is still busy (the family got new work meanwhile).
        OrphanDbRecovery.rerunReclaim = (_) async {
          await settle();
          return false;
        };
        await settle();
        await pumpEventQueue();
        expect(idleWaits, hasLength(1));
        idle.complete();
        await pumpEventQueue(times: 50);
        expect(
          idleWaits,
          hasLength(2),
          reason: 'the nested busy result registered its own wait',
        );
        await settle();
        await pumpEventQueue();
        expect(
          idleWaits,
          hasLength(2),
          reason: 'that wait is still pending: no duplicate wait',
        );
      },
    );
  });
}

class _CountingClaims implements ReclaimClaims {
  _CountingClaims(this.acquired);
  final List<String> acquired;
  @override
  Future<ReclaimClaim?> acquire(String family) async {
    acquired.add(family);
    return null; // someone else holds it: this test only observes that the re-run happened
  }

  @override
  Future<void> release(ReclaimClaim claim, int released) async {}
}
